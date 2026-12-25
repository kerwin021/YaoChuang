import AppKit
import Combine
import ConnectionKit
import SystemConfiguration

enum ConnectionMode: String, CaseIterable {
  case mac = "双端遥窗"
  case vnc = "对方免安装"
  case rdp = "Windows RDP"
  static func scheme(_ text: String) -> Self? {
    let value = text.lowercased()
    if value.hasPrefix("rdp://") { return .rdp }
    if value.hasPrefix("vnc://") { return .vnc }
    if value.hasPrefix(Invitation.scheme) { return .mac }
    return nil
  }
}

@MainActor
final class Connections: NSObject, ObservableObject {
  @Published var input = ""
  @Published private(set) var busy = false
  @Published var error: String?
  @Published private(set) var recent: [Recent] = []
  @Published private(set) var nearby: [NetService] = []
  @Published private(set) var discoveryError = false

  @Published var needsCode = false
  @Published var mode = ConnectionMode.mac
  var useVNC: Bool { mode == .vnc }
  var useRDP: Bool { mode == .rdp }
  @Published var certificate: RDPCertificate?
  private var rdp: RDPSession?
  private var vnc: VNCSession?
  @Published var pairingCode = ""
  @Published var progress = "正在连接"
  @Published var viewing = false
  @Published var sharing = false
  @Published var restarting = false
  var blocksUpdates: Bool {
    UpdateGate.blocked(
      connecting: busy, viewing: viewing, login: needsCode || certificate != nil, sharing: sharing)
  }
  private var pendingName: String?
  private var channel: Channel?
  private var desktop: Desktop?
  private var deadline: Task<Void, Never>?
  private var browser: NetServiceBrowser?
  private var resolving: NetService?
  private let historyKey = "recentHosts2"
  private let local = (SCDynamicStoreCopyLocalHostName(nil) as String?)?.lowercased()
  // Keep secrets off the Codable history path. A pending login is committed
  // only after the authenticated session delivers its first desktop frame.
  private typealias WindowsCredentials = (user: String, password: String)
  private var pendingLogin: WindowsCredentials?
  private var windowsLogins: [String: WindowsCredentials] = [:]

  func windowsCredentials(for address: String) -> (user: String, password: String)? {
    guard let target = try? RDPAddress(address) else { return nil }
    return windowsLogins[target.id]
  }

  override init() {
    super.init()
    if let data = UserDefaults.standard.data(forKey: historyKey),
      let decoded = try? JSONDecoder().decode([Recent].self, from: data)
    {
      recent = decoded.filter {
        (try? Address($0.id).id) == $0.id || (try? VNCAddress($0.id).id) == $0.id
          || (try? RDPAddress($0.id).id) == $0.id
      }
    }
  }

  func remove(_ entry: Recent? = nil) {
    if let entry { recent.removeAll { $0.id == entry.id } } else { recent.removeAll() }
    save()
  }

  private func save() {
    // Explicit removal, clearing and the history size limit all evict logins.
    let kept = Set(recent.map(\.id))
    windowsLogins = windowsLogins.filter { kept.contains($0.key) }
    UserDefaults.standard.set(try? JSONEncoder().encode(recent), forKey: historyKey)
  }

  func cancel() {
    resolving?.delegate = nil
    resolving?.stop()
    resolving = nil
    end()
  }

  func end(_ message: String? = nil) {
    deadline?.cancel()
    deadline = nil
    desktop?.shut()
    desktop = nil
    certificate = nil
    pendingLogin = nil
    rdp?.close()
    rdp = nil
    vnc?.close()
    vnc = nil
    let old = channel
    channel = nil
    old?.close()
    viewing = false
    busy = false
    error = message
    pairingCode = ""
  }

  func editAddress(_ text: String) {
    error = nil
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let detected = ConnectionMode.scheme(clean) { mode = detected }
    input = text
  }

  func reconnect(_ entry: Recent) {
    mode = ConnectionMode.scheme(entry.id) ?? .mac
    connect(entry.id, name: entry.name)
  }

  func connect(_ text: String, name: String? = nil) {
    guard !restarting, !busy, !viewing else { return }
    error = nil
    pendingName = name
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      if let detected = ConnectionMode.scheme(clean) { mode = detected }
      if clean.hasPrefix(Invitation.scheme) {
        input = ""
        let ticket = try Invitation(clean)
        input = ticket.address.id
        link(ticket)
        return
      }
      if useRDP {
        input = try RDPAddress(clean).id
      } else if useVNC {
        input = try VNCAddress(clean).id
      } else {
        input = try Address(clean).id
      }
      pairingCode = ""
      needsCode = true
    } catch AddressError.credentials {
      input = ""
      error = AddressError.credentials.localizedDescription
    } catch let issue { error = issue.localizedDescription }
  }

  func submitCode() {
    guard needsCode, !useRDP, !busy, !viewing else { return }
    error = nil
    do {
      if useVNC {
        let address = try VNCAddress(input)
        let session = try VNCSession(address, password: pairingCode)
        pairingCode = ""
        needsCode = false
        startVNC(session, address: address)
        return
      }
      let ticket = try Invitation(input, code: pairingCode)
      needsCode = false
      pairingCode = ""
      link(ticket)
    } catch let issue { error = issue.localizedDescription }
  }

  func loginWindows(user: String, password: String, resolution: RDPSize, accelerated: Bool) {
    guard needsCode, useRDP, !busy, !viewing else { return }
    error = nil
    do {
      let address = try RDPAddress(input)
      let login = try RDPLogin(username: user, password: password)
      let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/YCRemote")
      guard FileManager.default.isExecutableFile(atPath: executable.path) else {
        throw RDPError.helper
      }
      let session = RDPSession()
      session.challenge = { [weak self, weak session] cert in
        guard let self, self.rdp === session else { return }
        self.progress = "等待确认证书"
        self.certificate = cert
      }
      session.authenticated = { [weak self, weak session] in
        guard let self, let session, self.rdp === session else { return }
        self.progress = "正在接收 Windows 桌面"
      }
      session.ended = { [weak self, weak session] error in
        guard let self, let session, self.rdp === session else { return }
        if case .remote(1) = error, self.pendingLogin?.user == self.windowsLogins[address.id]?.user {
          self.windowsLogins[address.id] = nil
        }
        self.end(error.localizedDescription)
      }
      session.frame = { [weak self, weak session] image in
        guard let self, let session, self.rdp === session else { return }
        if self.desktop == nil {
          let desktop = Desktop()
          self.desktop = desktop
          desktop.directInput = { [weak session] in session?.send($0) }
          desktop.secureAttention = { [weak session] in session?.secureAttention() }
          desktop.changeResolution = { [weak session, weak desktop] value in
            guard let desktop else { return }
            let scale = desktop.screen.window?.backingScaleFactor ?? 2
            session?.resize(value.layout(points: desktop.screen.bounds.size, backing: scale))
          }
          desktop.resolutionChoice = resolution
          desktop.resolutionOptions = RDPSize.choices
          desktop.disconnect = { [weak self] in self?.end() }
          session.cursor = { [weak desktop] cursor in desktop?.setRemoteCursor(cursor) }
          desktop.open(
            "Windows  ·  " + address.endpoint.formatted(defaultPort: 3389), control: true)
          self.busy = false
          self.viewing = true
          self.windowsLogins[address.id] = self.pendingLogin
          self.pendingLogin = nil
          self.recent = Recent.adding(id: address.id, name: nil, to: self.recent)
          self.save()
        }
        self.desktop?.present(image)
      }
      try session.start(
        address, login: login, resolution: resolution, accelerated: accelerated,
        executable: executable)
      pendingLogin = (user.trimmingCharacters(in: .whitespacesAndNewlines), password)
      rdp = session
      progress = "正在连接 Windows"
      busy = true
      needsCode = false
    } catch let issue { error = issue.localizedDescription }
  }

  func confirmCertificate(_ allow: Bool) {
    certificate = nil
    progress = "正在登录 Windows"
    rdp?.respond(allow: allow)
  }

  private func startVNC(_ session: VNCSession, address: VNCAddress) {
    let name = pendingName
    progress = "正在连接 VNC"
    busy = true
    vnc = session
    session.authenticated = { [weak self] in self?.progress = "正在接收画面" }
    session.ended = { [weak self, weak session] issue in
      guard let self, let session, self.vnc === session else { return }
      self.end(issue.localizedDescription)
    }
    session.frame = { [weak self, weak session] image in
      guard let self, let session, self.vnc === session else { return }
      if self.desktop == nil {
        let desktop = Desktop()
        self.desktop = desktop
        desktop.directInput = { [weak session] action in session?.send(action) }
        desktop.disconnect = { [weak self] in self?.end() }
        desktop.open(name ?? address.endpoint.formatted(defaultPort: 5900), control: true)
        self.busy = false
        self.viewing = true
        self.recent = Recent.adding(id: address.id, name: name, to: self.recent)
        self.save()
      }
      self.desktop?.present(image)
    }
    session.start()
  }

  private func link(_ ticket: Invitation) {
    let address = ticket.address
    let name = pendingName
    let peer = Channel(ticket)
    progress = "正在建立加密连接"
    busy = true
    channel = peer
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(65))
      if !Task.isCancelled { self?.end("等待同意超时，请重新连接。") }
    }
    peer.ready = { [weak self, weak peer] in
      self?.progress = "等待对方同意"
      peer?.send(.request, Data([2]))
    }
    peer.ended = { [weak self, weak peer] issue in
      if let self, let peer, self.channel === peer {
        self.end(issue.localizedDescription)
      }
    }
    peer.latency = { [weak self] ms in self?.desktop?.rtt = ms }
    peer.received = { [weak self, weak peer] type, body in
      guard let self, let peer, self.channel === peer else { return }
      switch type {
      case .rejected: self.end(LinkError.denied.localizedDescription)
      case .stop: self.end("对方已停止共享。")
      case .accepted where self.desktop == nil && body.count == 1:
        self.deadline?.cancel()
        self.progress = "正在接收画面"
        let desktop = Desktop()
        self.desktop = desktop
        desktop.noVideo = { [weak self] in self?.end("未收到画面，请检查对方的录屏权限并重新共享。") }
        desktop.disconnect = { [weak self] in self?.end() }
        desktop.send = { [weak peer] type, bytes in peer?.send(type, bytes) }
        desktop.open(name ?? address.id, control: body.first == 1)
      case .video:
        guard let desktop = self.desktop else {
          self.end(LinkError.invalid.localizedDescription)
          return
        }
        do {
          try desktop.render(body)
          if !self.viewing {
            self.busy = false
            self.viewing = true
            self.recent = Recent.adding(address, name: name, to: self.recent)
            self.save()
          }
        } catch { self.end("画面解码失败，请确认两端都是新版遥窗。") }
      default: self.end(LinkError.invalid.localizedDescription)
      }
    }
    peer.start()
  }

  func browse(_ enabled: Bool) {
    browser?.delegate = nil
    browser?.stop()
    browser = nil
    nearby = []
    discoveryError = false
    guard enabled, !useRDP else { return }
    let search = NetServiceBrowser()
    browser = search
    search.delegate = self
    search.searchForServices(
      ofType: useVNC ? VNCAddress.service : Invitation.service, inDomain: "local.")
  }

  func resolve(_ item: NetService) {
    guard !busy else { return }
    busy = true
    error = nil
    resolving = item
    item.delegate = self
    item.resolve(withTimeout: 5)
  }
}

// NetService schedules its delegate callbacks on the initiating (main) run loop.
extension Connections: @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate
{
  func netServiceBrowser(
    _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
  ) {
    guard self.browser === browser, !nearby.contains(service) else { return }
    nearby.append(service)
    nearby.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func netServiceBrowser(
    _ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool
  ) {
    nearby.removeAll { $0 == service }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    discoveryError = true
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard sender === resolving else { return }
    let target = sender.hostName
    let port = sender.port
    let name = sender.name
    cancel()
    guard let target, port > 0 else {
      error = "未获取到设备地址，请直接输入 IP。"
      return
    }
    if let local, target.lowercased() == local + ".local." {
      error = "这是本机，请选择另一台 Mac。"
      return
    }
    connect("\(target):\(port)", name: name)
  }

  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    guard sender === resolving else { return }
    cancel()
    error = "无法获取设备地址，请检查网络或直接输入 IP。"
  }
}
