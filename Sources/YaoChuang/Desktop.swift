import AVFoundation
import AppKit
import ConnectionKit
import SwiftUI

@MainActor final class Desktop: NSObject, ObservableObject, NSWindowDelegate {
  @Published var resolution = "等待画面"
  @Published var rtt: Int?
  @Published var fps = 0
  @Published var quality = Quality.auto
  @Published var controlling = false
  private(set) var allowed = false
  private(set) var vnc = false
  var secureAttention: (() -> Void)?
  var directInput: ((ControlEvent) -> Void)?
  private let reader = VideoReader()
  let screen = RemoteScreen(frame: .zero)
  private var window: NSWindow?
  private var monitor: Task<Void, Never>?
  var disconnect: () -> Void = {}
  var changeResolution: (RDPSize) -> Void = { _ in }
  var resolutionChoice: RDPSize = .retina2880
  var resolutionOptions: [RDPSize] = RDPSize.choices
  var noVideo: () -> Void = {}
  var send: (Packet, Data) -> Void = { _, _ in }
  private var frames = 0
  private var hasVideo = false
  private var recoveries = 0

  func open(_ title: String, control: Bool) {
    screen.windows = secureAttention != nil
    vnc = directInput != nil && !screen.windows
    allowed = control
    controlling = control
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    self.window = window
    window.isReleasedWhenClosed = false
    window.title = "遥窗  ·  " + title
    window.collectionBehavior = [.fullScreenPrimary]
    window.contentMinSize = CGSize(width: 620, height: 360)
    window.delegate = self
    screen.submit = { [weak self] action in
      guard let self, self.controlling || action.kind == .release, self.allowed else { return }
      if let directInput = self.directInput {
        directInput(action)
        return
      }
      guard let body = try? JSONEncoder().encode(action) else { return }
      self.send(.input, body)
    }
    window.contentView = NSHostingView(rootView: DesktopView(desktop: self))
    if let area = NSScreen.main?.visibleFrame {
      window.setContentSize(
        NSSize(width: min(1280, area.width * 0.82), height: min(800, area.height * 0.82)))
    }
    window.center()
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(screen)
    monitor = Task { [weak self] in
      var wait = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !Task.isCancelled else { return }
        self.fps = self.frames
        self.frames = 0
        wait += 1
        if !self.hasVideo && wait > 14 {
          self.noVideo()
          return
        }
      }
    }
  }

  // Match the first frame, but never fight subsequent user resizes or fullscreen.
  private func fitInitialWindow(_ size: CGSize) {
    guard screen.sourceSize == .zero, let window, !window.styleMask.contains(.fullScreen),
      let content = window.contentView, size.width > 0, size.height > 0
    else { return }
    let rect = AVMakeRect(aspectRatio: size, insideRect: content.bounds)
    guard rect.width >= 620, rect.height >= 360 else { return }
    window.setContentSize(rect.size)
    window.center()
  }

  func present(_ image: CGImage) {
    let size = CGSize(width: image.width, height: image.height)
    if screen.sourceSize != size {
      fitInitialWindow(size)
      screen.sourceSize = size
      resolution = "\(image.width) × \(image.height)"
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    screen.bitmap.contents = image
    CATransaction.commit()
    frames += 1
    hasVideo = true
  }

  func render(_ data: Data) throws {
    let sample = try reader.unpack(data)
    let dims = CMVideoFormatDescriptionGetDimensions(sample.formatDescription!)
    let size = CGSize(width: Int(dims.width), height: Int(dims.height))
    if size != screen.sourceSize {
      screen.sourceSize = size
      resolution = "\(dims.width) × \(dims.height)"
    }
    let renderer = screen.video.sampleBufferRenderer
    if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
      renderer.flush()
      recoveries += 1
      guard recoveries < 4 else { throw LinkError.invalid }
      send(.sync, Data())
    } else {
      renderer.enqueue(sample)
      frames += 1
      hasVideo = true
      recoveries = 0
    }
    send(.ack, Data())
  }
  func toggleControl() {
    if controlling { screen.releaseAll() }
    controlling.toggle()
    window?.makeFirstResponder(screen)
  }
  func fullscreen() { window?.toggleFullScreen(nil) }
  func setRemoteCursor(_ cursor: RDPCursor) {
    screen.remoteCursor = cursor
    window?.invalidateCursorRects(for: screen)
  }
  func windowDidBecomeKey(_ notification: Notification) { window?.makeFirstResponder(screen) }
  func windowDidResignKey(_ notification: Notification) { screen.releaseAll() }
  func windowDidEnterFullScreen(_ notification: Notification) { screen.fillWindow = true }
  func windowDidExitFullScreen(_ notification: Notification) { screen.fillWindow = false }
  func windowWillClose(_ notification: Notification) { disconnect() }
  func shut() {
    monitor?.cancel()
    screen.releaseAll()
    screen.video.sampleBufferRenderer.flush()
    window?.delegate = nil
    window?.close()
    window?.contentView = nil
    window = nil
  }
}

struct DesktopView: View {
  @ObservedObject var desktop: Desktop
  var body: some View {
    GeometryReader { geometry in
      ScreenView(view: desktop.screen)
        .frame(width: geometry.size.width, height: geometry.size.height)
        .background(.black)
        .overlay(alignment: .trailing) {
          SessionControls(desktop: desktop, height: geometry.size.height)
        }
    }
  }
}

private struct SessionControls: View {
  @ObservedObject var desktop: Desktop
  let height: CGFloat
  @State private var expanded = false
  @State private var hovering = false
  @State private var position: CGFloat = 0.5
  @GestureState private var translation: CGFloat = 0
  @State private var hide: Task<Void, Never>?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var travel: CGFloat { max(0, height - 148) }
  private var statusColor: Color {
    if let rtt = desktop.rtt { return rtt < 100 ? .mint : .orange }
    return .cyan
  }
  private func toggle(_ open: Bool) {
    hide?.cancel()
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { expanded = open }
    desktop.screen.window?.makeFirstResponder(desktop.screen)
    if open && !hovering { scheduleHide() }
  }
  private func scheduleHide() {
    hide?.cancel()
    hide = Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      if !Task.isCancelled && !hovering { toggle(false) }
    }
  }
  var body: some View {
    HStack(spacing: 0) {
      if expanded {
        panel.transition(.opacity.combined(with: .move(edge: .trailing)))
        Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 50)
      }
      handle
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .environment(\.colorScheme, .dark)
    .background(Color(red: 0.07, green: 0.09, blue: 0.13).opacity(backgroundOpacity))
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.2)).allowsHitTesting(false)
    }
    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    .contentShape(Rectangle())
    .onHover { inside in
      hovering = inside
      hide?.cancel()
      if !inside && expanded { scheduleHide() }
    }
    .onDisappear { hide?.cancel() }
    .offset(y: verticalOffset)
    .padding(.trailing, 8)
  }

  private var verticalOffset: CGFloat {
    let halfTravel = travel / 2
    let offset = (position - 0.5) * travel + translation
    return min(halfTravel, max(-halfTravel, offset))
  }

  private var backgroundOpacity: Double {
    if expanded { return 0.94 }
    return hovering ? 0.88 : 0.58
  }

  private var dragGesture: some Gesture {
    DragGesture(minimumDistance: 5, coordinateSpace: .global)
      .updating($translation) { value, state, _ in state = value.translation.height }
      .onEnded { value in
        let delta = value.translation.height / max(1, travel)
        position = min(1, max(0, position + delta))
      }
  }

  private var handle: some View {
    Button {
      toggle(!expanded)
    } label: {
      VStack(spacing: 7) {
        Circle().fill(statusColor).frame(width: 6, height: 6)
        Image(systemName: expanded ? "chevron.right" : "chevron.left")
          .font(.system(size: 12, weight: .semibold))
        HStack(spacing: 2) {
          ForEach(0..<3) { _ in Circle().fill(.white.opacity(0.58)).frame(width: 2, height: 2) }
        }
      }.frame(width: 28, height: expanded ? 86 : 58).contentShape(Rectangle())
    }
    .accessibilityLabel(expanded ? "收起远程操作" : "展开远程操作")
    .help("点击展开或收起，拖动可调整位置")
    .simultaneousGesture(dragGesture)
  }

  private var panel: some View {
    VStack(spacing: 10) {
      HStack(spacing: 9) {
        if desktop.secureAttention != nil {
          RDPResolutionMenu(selection: $desktop.resolutionChoice)
            .frame(width: 172, alignment: .leading)
            .onChange(of: desktop.resolutionChoice) { _, value in
              desktop.changeResolution(value)
              desktop.screen.window?.makeFirstResponder(desktop.screen)
            }
        } else if desktop.vnc {
          Label("VNC", systemImage: "lock.open").foregroundStyle(.orange)
            .help("标准 VNC 不加密画面和按键。建议通过加密 VPN 使用。")
        } else {
          Picker("画质", selection: $desktop.quality) {
            ForEach(Quality.allCases) { q in Text(q.label).tag(q) }
          }.labelsHidden().frame(width: 98)
            .onChange(of: desktop.quality) { _, value in
              desktop.send(.quality, Data([value.rawValue]))
              desktop.screen.window?.makeFirstResponder(desktop.screen)
            }
        }
        Spacer(minLength: 4)
        Text(desktop.resolution)
        Text("\(desktop.fps) fps").foregroundStyle(.white.opacity(0.74))
        if let ms = desktop.rtt { Text("\(ms) ms") }
      }.font(.system(size: 12, weight: .medium)).monospacedDigit()
        .help("分辨率、每秒显示的画面更新次数和网络往返时间。静止时更新次数会降低。")
      HStack(spacing: 16) {
        Button {
          desktop.toggleControl()
        } label: {
          Label(
            desktop.controlling ? "控制中" : "仅观看",
            systemImage: desktop.controlling ? "cursorarrow" : "eye")
        }.disabled(!desktop.allowed).help(desktop.allowed ? "切换观看和控制" : "被控端仅允许观看")
        if let secureAttention = desktop.secureAttention {
          Button("Ctrl + Alt + Del") {
            secureAttention()
            desktop.screen.window?.makeFirstResponder(desktop.screen)
          }.disabled(!desktop.controlling)
        }
        Spacer(minLength: 0)
        Button {
          toggle(false)
          desktop.fullscreen()
        } label: {
          Image(systemName: "arrow.up.left.and.arrow.down.right")
        }.help("切换全屏").accessibilityLabel("切换全屏")
        Button("断开", role: .destructive) { desktop.disconnect() }.foregroundStyle(
          Color(red: 1, green: 0.52, blue: 0.49))
      }.font(.system(size: 13, weight: .medium)).frame(height: 24)
    }.frame(width: 310, height: 86).padding(.horizontal, 16)
  }
}

struct ScreenView: NSViewRepresentable {
  let view: RemoteScreen
  func makeNSView(context: Context) -> RemoteScreen { view }
  func updateNSView(_ nsView: RemoteScreen, context: Context) {}
}

final class RemoteScreen: NSView {
  let video = AVSampleBufferDisplayLayer()
  let bitmap = CALayer()
  var sourceSize: CGSize = .zero { didSet { needsLayout = true } }
  var submit: (ControlEvent) -> Void = { _ in }
  private var sentKeys: Set<UInt16> = []
  private var dragging = false
  var windows = false
  var remoteCursor: RDPCursor = .arrow
  var fillWindow = false { didSet { needsLayout = true } }
  override var acceptsFirstResponder: Bool { true }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    video.videoGravity = .resizeAspect
    layer?.addSublayer(video)
    bitmap.contentsGravity = .resizeAspect
    bitmap.minificationFilter = .linear
    layer?.addSublayer(bitmap)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    setAccessibilityLabel("远程桌面")
  }
  required init?(coder: NSCoder) { fatalError() }
  private var picture: CGRect {
    guard sourceSize.width > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
    guard fillWindow else { return AVMakeRect(aspectRatio: sourceSize, insideRect: bounds) }
    let aspect = sourceSize.width / sourceSize.height
    let size = bounds.width / bounds.height > aspect
      ? CGSize(width: bounds.width, height: bounds.width / aspect)
      : CGSize(width: bounds.height * aspect, height: bounds.height)
    return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                  width: size.width, height: size.height)
  }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    video.frame = bounds
    bitmap.frame = bounds
    video.videoGravity = fillWindow ? .resizeAspectFill : .resizeAspect
    bitmap.contentsGravity = fillWindow ? .resizeAspectFill : .resizeAspect
    CATransaction.commit()
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.acceptsMouseMovedEvents = true
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    layer?.contentsScale = scale
    bitmap.contentsScale = scale
    window?.makeFirstResponder(self)
  }
  func releaseAll() {
    submit(ControlEvent(.release))
    sentKeys.removeAll()
    dragging = false
  }
  override func resignFirstResponder() -> Bool {
    releaseAll()
    return true
  }
  override func cursorUpdate(with event: NSEvent) { applyCursor() }
  override func resetCursorRects() {
    addCursorRect(bounds, cursor: currentCursor())
  }
  private func currentCursor() -> NSCursor {
    switch remoteCursor {
    case .arrow: return .arrow
    case .hidden: return .init(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    case let .shape(image, hotSpot): return NSCursor(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)), hotSpot: hotSpot)
    }
  }
  private func applyCursor() { currentCursor().set() }

  private func pointer(_ e: NSEvent, _ kind: ControlEvent.Kind) {
    let p = convert(e.locationInWindow, from: nil)
    let rect = picture
    guard rect.width > 0, rect.height > 0 else { return }
    var point = ControlEvent.normalized(p, rect: rect)
    if point == nil && dragging {
      point = CGPoint(
        x: min(1, max(0, (p.x - rect.minX) / rect.width)),
        y: min(1, max(0, (p.y - rect.minY) / rect.height)))
    }
    guard let point else { return }
    var action = ControlEvent(kind, x: point.x, y: point.y, flags: UInt64(e.modifierFlags.rawValue))
    if kind == .down || kind == .up {
      window?.makeFirstResponder(self)
      action.code = UInt16(clamping: e.buttonNumber)
      action.count = e.clickCount
      dragging = kind == .down
    }
    if kind == .scroll {
      let scale: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
      action.dx = Int((e.scrollingDeltaX * scale).rounded())
      action.dy = Int((e.scrollingDeltaY * scale).rounded())
    }
    submit(action)
  }
  override func mouseDown(with event: NSEvent) { pointer(event, .down) }
  override func mouseUp(with event: NSEvent) { pointer(event, .up) }
  override func rightMouseDown(with event: NSEvent) { pointer(event, .down) }
  override func rightMouseUp(with event: NSEvent) { pointer(event, .up) }
  override func otherMouseDown(with event: NSEvent) { pointer(event, .down) }
  override func otherMouseUp(with event: NSEvent) { pointer(event, .up) }
  override func mouseMoved(with event: NSEvent) { pointer(event, .move) }
  override func mouseDragged(with event: NSEvent) { pointer(event, .move) }
  override func rightMouseDragged(with event: NSEvent) { pointer(event, .move) }
  override func otherMouseDragged(with event: NSEvent) { pointer(event, .move) }
  override func scrollWheel(with event: NSEvent) { pointer(event, .scroll) }
  override func flagsChanged(with event: NSEvent) {
    if windows {
      // Modifier state is carried on every event. No ordinary key has this code.
      submit(ControlEvent(.keyUp, flags: UInt64(event.modifierFlags.rawValue), code: UInt16.max))
    } else {
      super.flagsChanged(with: event)
    }
  }
  override func keyDown(with event: NSEvent) {
    sentKeys.insert(event.keyCode)
    submit(ControlEvent(.keyDown, flags: UInt64(event.modifierFlags.rawValue), code: event.keyCode))
  }
  override func keyUp(with event: NSEvent) {
    if sentKeys.remove(event.keyCode) != nil {
      submit(ControlEvent(.keyUp, flags: UInt64(event.modifierFlags.rawValue), code: event.keyCode))
    }
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, window?.firstResponder === self,
      event.modifierFlags.contains(.command), ![12, 13, 46, 4].contains(event.keyCode),
      !(event.keyCode == 3 && event.modifierFlags.contains(.control))
    else { return false }
    // AppKit may consume the key-up for a Command equivalent.
    keyDown(with: event)
    keyUp(with: event)
    return true
  }
}
