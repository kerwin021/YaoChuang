import AppKit
import ConnectionKit
import Network
import SwiftUI
import SystemConfiguration

@MainActor final class Host: ObservableObject {
  enum Phase { case idle, starting, waiting, request, active }
  @Published var phase = Phase.idle
  @Published var message: String?
  @Published var address = ""
  @Published var control = false
  @Published private(set) var invitation: InvitationWindow?
  var code: String { invitation?.code ?? "" }
  @Published var endpoint = ""
  @Published var copied = false
  @Published var screenAccess = false
  @Published var inputAccess = false
  private var listener: NWListener?
  private var session: Channel?
  private var capture: Capture?
  private let events = InputSink()
  private var expiry: Task<Void, Never>?
  private var requestDeadline: Task<Void, Never>?
  private var clipboardVersion: Int?
  let addresses: [String]
  init() {
    addresses = Self.localAddresses()
    address = addresses.first ?? ""
  }
  func permissions() {
    screenAccess = CGPreflightScreenCaptureAccess()
    inputAccess = AXIsProcessTrusted()
    if phase == .active && (!screenAccess || (control && !inputAccess)) {
      finish("权限已变更，共享已停止。")
    }
    if !inputAccess { control = false }
  }
  func askScreen() {
    _ = CGRequestScreenCaptureAccess()
    permissions()
    if !screenAccess { message = "请在「隐私与安全性 → 录屏与系统录音」中允许遥窗，再重新打开应用。" }
  }
  func askInput() {
    _ = AXIsProcessTrustedWithOptions(
      [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    permissions()
  }
  static func localAddresses() -> [String] {
    var values = [String]()
    var head: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&head) == 0, let head {
      defer { freeifaddrs(head) }
      for ptr in sequence(first: head, next: { $0.pointee.ifa_next }) {
        let item = ptr.pointee
        guard let addr = item.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
          item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0
        else { continue }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(
          addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
          == 0
        {
          let ip = String(cString: buf)
          if !values.contains(ip), !ip.hasPrefix("169.254.") { values.append(ip) }
        }
      }
    }
    if let local = SCDynamicStoreCopyLocalHostName(nil) as String? {
      values.append(local + ".local")
    }
    return values
  }

  func start() {
    permissions()
    guard phase == .idle, screenAccess, !address.isEmpty else { return }
    message = nil
    phase = .starting
    invitation = InvitationWindow()
    do {
      let server = try NWListener(using: Invitation.parameters(), on: 49580)
      listener = server
      server.service = NWListener.Service(name: HostName.current, type: Invitation.service)
      server.stateUpdateHandler = { [weak self, weak server] state in
        MainActor.assumeIsolated {
          guard let self, let server, self.listener === server else { return }
          if case .failed = state { self.finish("无法监听，请检查本地网络权限或端口 49580。") }
          if case .ready = state, self.phase == .starting { self.phase = .waiting }
        }
      }
      server.newConnectionHandler = { [weak self, weak server] connection in
        MainActor.assumeIsolated {
          guard let self, let server, self.listener === server, self.session == nil,
            self.phase == .waiting
          else {
            connection.cancel()
            return
          }
          self.accept(connection)
        }
      }
      server.start(queue: .main)
      expiry = Task { [weak self] in
        try? await Task.sleep(for: InvitationWindow.lifetime)
        if !Task.isCancelled { self?.finish("邀请已过期，请重新生成。") }
      }
    } catch { finish("无法开始共享，请检查本地网络或端口。") }
  }
  private func accept(_ raw: NWConnection) {
    let channel = Channel(raw, code: code)
    session = channel
    channel.ended = { [weak self, weak channel] error in
      guard let self, let channel, self.session === channel else { return }
      if self.phase == .waiting {
        self.session = nil
        self.requestDeadline?.cancel()
        if error == .code {
          self.invitation?.fail()
          if self.invitation?.remaining == 0 {
            self.finish("邀请码已连续验证失败 3 次，请重新生成邀请。")
          }
        }
      } else {
        self.finish("连接已结束。")
      }
    }
    channel.latency = { [weak self] in self?.capture?.adjust($0) }
    channel.received = { [weak self, weak channel] type, body in
      guard let self, let channel, self.session === channel else { return }
      if self.phase == .waiting, type == .request, body == Data([2]) {
        guard self.invitation?.consume() == true else {
          self.finish("邀请已过期，请重新生成。")
          return
        }
        self.listener?.cancel()
        self.listener = nil
        self.clearCode()
        self.phase = .request
        self.endpoint = "\(raw.endpoint)"
        self.expiry?.cancel()
        self.limit(60)
        NSApp.requestUserAttention(.criticalRequest)
        return
      }
      guard self.phase == .active, let capture = self.capture else {
        channel.close(.invalid)
        return
      }
      switch type {
      case .input:
        if self.control, let event = try? JSONDecoder().decode(ControlEvent.self, from: body) {
          self.events.apply(event, bounds: capture.bounds)
        }
      case .quality:
        if let value = body.first, let profile = Quality(rawValue: value) {
          capture.switchTo(profile)
        }
      case .sync: capture.sync()
      case .ack: capture.acknowledge()
      default: channel.close(.invalid)
      }
    }
    limit(12)
    channel.start()
  }

  private func limit(_ seconds: Int) {
    requestDeadline?.cancel()
    requestDeadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      if !Task.isCancelled { self?.session?.close(.timeout) }
    }
  }
  func allow() {
    guard phase == .request, let session else { return }
    permissions()
    guard screenAccess else {
      finish("录屏权限已关闭。")
      return
    }
    requestDeadline?.cancel()
    phase = .active
    let stream = Capture()
    capture = stream
    stream.failed = { [weak self] reason in self?.finish(reason) }
    stream.output = { [weak session] data in session?.send(.video, data) }
    session.send(.accepted, Data([control ? 1 : 0]))
    Task { [weak self] in
      do { try await stream.start() } catch {
        if self?.capture === stream { self?.finish("无法采集主屏幕，请检查录屏权限并重启遥窗。") }
      }
    }
  }
  func copy(_ value: String) {
    let board = NSPasteboard.general
    board.clearContents()
    board.setString(value, forType: .string)
    clipboardVersion = board.changeCount
    copied = true
  }
  private func clearCode() {
    if let clipboardVersion, NSPasteboard.general.changeCount == clipboardVersion {
      NSPasteboard.general.clearContents()
    }
    clipboardVersion = nil
    invitation = nil
    copied = false
  }
  func finish(_ reason: String? = nil) {
    let previous = phase
    phase = .idle
    expiry?.cancel()
    requestDeadline?.cancel()
    listener?.cancel()
    listener = nil
    events.release()
    capture?.stop()
    capture = nil
    let old = session
    session = nil
    if previous == .request || previous == .active {
      old?.send(previous == .request ? .rejected : .stop) { old?.close() }
      Task {
        try? await Task.sleep(for: .milliseconds(300))
        old?.close()
      }
    } else {
      old?.close()
    }
    clearCode()
    control = false
    message = reason
  }
}

enum HostName {
  static var current: String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac" }
}

struct Share: View {
  @Environment(\.dismiss) private var dismiss
  @StateObject private var host = Host()
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(spacing: 12) {
        Image(systemName: "rectangle.on.rectangle").font(.system(size: 22)).foregroundStyle(blue)
        Text(host.phase == .active ? "正在共享主屏幕" : "共享此 Mac").font(.title2.bold())
        Spacer()
        if host.phase == .active { Circle().fill(.green).frame(width: 10, height: 10) }
      }
      switch host.phase {
      case .idle:
        Text("邀请另一台 Mac 查看主屏幕。收到连接请求后，你可以决定是否允许键鼠控制。").foregroundStyle(.secondary).lineSpacing(3)
        HStack {
          Label("屏幕录制", systemImage: "display")
          Spacer()
          if host.screenAccess {
            Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Button("请求授权") { host.askScreen() }
          }
        }
        HStack {
          Label("辅助功能（控制时需要）", systemImage: "cursorarrow")
          Spacer()
          if host.inputAccess {
            Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Button("请求授权") { host.askInput() }
          }
        }
        if let message = host.message { Text(message).font(.callout).foregroundStyle(.secondary) }
        if host.addresses.isEmpty { Text("没有可用地址，请检查网络并重新打开此页。").foregroundStyle(.orange) }
        HStack {
          Button("取消") { dismiss() }
          Spacer()
          Button("生成一次性邀请") { host.start() }.disabled(!host.screenAccess || host.address.isEmpty)
            .buttonStyle(.borderedProminent)
        }
      case .starting, .waiting:
        Picker("连接地址", selection: $host.address) {
          ForEach(host.addresses, id: \.self) { Text($0).tag($0) }
        }.onChange(of: host.address) { _, _ in host.copied = false }
        VStack(spacing: 6) {
          Text("一次性邀请码").foregroundStyle(.secondary)
          Text(host.code).font(.system(size: 40, weight: .semibold, design: .monospaced))
            .tracking(8).foregroundStyle(blue).textSelection(.enabled)
          if let remaining = host.invitation?.remaining, remaining < InvitationWindow.attemptLimit {
            Text("验证失败，还可尝试 \(remaining) 次").font(.callout).foregroundStyle(.orange)
          }
        }.padding(16).frame(maxWidth: .infinity).background(
          blue.opacity(0.06), in: .rect(cornerRadius: 12))
        Text("邀请码 3 分钟内有效，输错 3 次即失效。请只告诉你信任的人。").foregroundStyle(.secondary)
          .lineSpacing(3)
        HStack {
          Button("取消邀请") { host.finish() }
          Spacer()
          Button(host.copied ? "已复制邀请" : "复制邀请") {
            if let ticket = try? Invitation(host.address, code: host.code) {
              host.copy(ticket.link)
            }
          }.buttonStyle(.borderedProminent).disabled(host.phase != .waiting)
        }
      case .request:
        Text("来自 \(host.endpoint) 的连接请求").font(.headline).lineLimit(2)
        Text("对方将看到整个主屏幕，包括通知和打开的文件。请核对来源后再同意。").foregroundStyle(.secondary)
        Toggle("同时允许键盘和鼠标控制", isOn: $host.control).disabled(!host.inputAccess)
        if !host.inputAccess { Button("授权辅助功能") { host.askInput() } }
        HStack {
          Button("拒绝", role: .destructive) { host.finish() }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(host.control ? "同意并允许控制" : "同意观看") { host.allow() }.buttonStyle(.borderedProminent)
        }
      case .active:
        Text(host.control ? "对方可以查看和操作这台 Mac。" : "对方只能查看主屏幕。").font(.headline)
        Text(host.endpoint).foregroundStyle(.secondary)
        Button("停止共享", role: .destructive) { host.finish("共享已停止。") }.buttonStyle(.borderedProminent)
          .tint(.red)
      }
    }.frame(width: 366).padding(28).fixedSize(horizontal: false, vertical: true)
      .interactiveDismissDisabled(host.phase != .idle)
      .onAppear { host.permissions() }
      .onDisappear { host.finish() }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      ) { _ in host.permissions() }
      .onReceive(
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
      ) { _ in host.finish("电脑休眠，已停止共享。") }
      .onReceive(
        NSWorkspace.shared.notificationCenter.publisher(
          for: NSWorkspace.sessionDidResignActiveNotification)
      ) { _ in host.finish("用户已切换，已停止共享。") }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification))
    { _ in host.finish() }
  }
}
