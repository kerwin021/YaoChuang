import CSharedFrames
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Security

public struct RDPAddress: Hashable {
  public let endpoint: Address
  public var id: String { "rdp://" + endpoint.formatted(defaultPort: 3389) }
  public init(_ input: String) throws {
    var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.lowercased().hasPrefix("rdp://") { value.removeFirst(6) }
    endpoint = try Address(value, defaultPort: 3389)
  }
}

public enum RDPSize: String, CaseIterable, Codable, Sendable {
  case retina1980 = "1980 × 1287"
  case retina2200 = "2200 × 1430"
  case retina2480 = "2480 × 1612"
  case qhd = "2560 × 1440"
  case retina2880 = "2880 × 1800"
  case retina3200 = "3200 × 2000"
  case uhd = "3840 × 2160"
  case fiveK = "5120 × 2880"

  public func layout(points: CGSize, backing: CGFloat) -> RDPLayout {
    switch self {
    case .retina1980: return RDPLayout(1980, 1287, 100)
    case .retina2200: return RDPLayout(2200, 1430, 100)
    case .retina2480: return RDPLayout(2480, 1612, 100)
    case .qhd: return RDPLayout(2560, 1440, 100)
    case .retina2880: return RDPLayout(2880, 1800, 100)
    case .retina3200: return RDPLayout(3200, 2000, 100)
    case .uhd: return RDPLayout(3840, 2160, 100)
    case .fiveK: return RDPLayout(5120, 2880, 100)
    }
  }

  public struct Group: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let sizes: [RDPSize]
    fileprivate init(_ title: String, _ sizes: [RDPSize]) {
      id = title
      self.title = title
      self.sizes = sizes
    }
  }
  public static let groups: [Group] = [
    Group("Retina 高清", [.retina1980, .retina2200, .retina2480, .retina2880, .retina3200]),
    Group("标准超高清", [.qhd, .uhd, .fiveK])
  ]
  public static var choices: [RDPSize] { groups.flatMap(\.sizes) }
}

public struct RDPLayout: Equatable, Sendable {
  public let width, height, scale: Int
  fileprivate init(_ w: Int, _ h: Int, _ dpi: Int = 100) {
    width = w
    height = h
    scale = dpi
  }
  public var size: CGSize { CGSize(width: width, height: height) }
}

public enum RDPCursor {
  case arrow, hidden, shape(CGImage, CGPoint)
  init(_ packet: Data) throws {
    if packet.isEmpty { self = .arrow; return }
    if packet.count == 1 && packet[0] == 1 { self = .hidden; return }
    guard packet.count >= 8 else { throw RDPError.protocolError }
    let w = Int(packet.number(0, UInt16.self)), h = Int(packet.number(2, UInt16.self))
    let x = Int(packet.number(4, UInt16.self)), y = Int(packet.number(6, UInt16.self))
    guard (1...384).contains(w), (1...384).contains(h), x < w, y < h,
          packet.count == 8 + w*h*4,
          let provider = CGDataProvider(data: packet.dropFirst(8) as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
              bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { throw RDPError.protocolError }
    self = .shape(image, CGPoint(x: x, y: y))
  }
}

public enum RDPError: LocalizedError {
  case credentials, helper, certificate, protocolError, timeout
  case remote(UInt8)
  public var errorDescription: String? {
    switch self {
    case .credentials: return "请填写 Windows 用户名和账户密码，不能使用 PIN。"
    case .helper: return "无法启动 RDP 组件，请重新安装完整的遥窗应用。"
    case .certificate: return "无法验证 Windows 证书，连接已取消。"
    case .protocolError: return "RDP 会话异常结束，请检查网络和远程桌面设置。"
    case .timeout: return "等待 Windows 桌面超时，请检查远端状态。"
    case .remote(0): return "Windows 远程桌面连接已结束。"
    case .remote(1): return "登录失败，请核对用户名、域和账户密码。"
    case .remote(2): return "账号受限，请确认该账号具有远程桌面登录权限。"
    case .remote(3): return "Windows 密码已过期，请先在 Windows 上更新。"
    case .remote(4): return "无法建立安全连接，请确认远端支持 TLS 和 NLA。"
    case .remote(5): return "找不到该主机，请核对电脑名称或使用 IP 地址。"
    case .remote: return "连接失败，请检查 Windows 远程桌面、网络和端口。"
    }
  }
}

public struct RDPLogin {
  public let user: String
  public let domain: String
  private let password: String
  public init(username: String, password: String) throws {
    let value = username.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = value.split(separator: "\\", omittingEmptySubsequences: false)
    guard parts.count <= 2, let last = parts.last, !last.isEmpty, !parts[0].isEmpty,
      !value.contains(where: { $0.isNewline || $0 == "\0" }),
      !password.contains("\0"), (1...4096).contains(password.utf8.count),
      parts.allSatisfy({ $0.utf8.count <= 1024 })
    else { throw RDPError.credentials }
    user = String(last)
    domain = parts.count == 2 ? String(parts[0]) : ""
    self.password = password
  }
  fileprivate func packet(_ target: Address, size: RDPLayout, accelerated: Bool) -> Data {
    let fields = [target.host, user, domain, password]
    var result = Data()
    result.appendNumber(target.port)
    result.appendNumber(UInt16(size.width))
    result.appendNumber(UInt16(size.height))
    for field in fields { result.appendNumber(UInt16(field.utf8.count)) }
    result.appendNumber(UInt16((accelerated ? 1 : 0) | (size.scale == 200 ? 2 : 0)))
    for field in fields { result.append(contentsOf: field.utf8) }
    return result
  }
}

public struct RDPCertificate: Identifiable {
  public let id = UUID()
  public let host: String
  public let fingerprint: String
  public let trusted: Bool
  fileprivate init(pem: Data, host: String) throws {
    guard let text = String(data: pem, encoding: .ascii) else { throw RDPError.certificate }
    var chain = [SecCertificate]()
    for item in text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst() {
      guard let end = item.range(of: "-----END CERTIFICATE-----"),
        let data = Data(
          base64Encoded: String(item[..<end.lowerBound]), options: .ignoreUnknownCharacters),
        let cert = SecCertificateCreateWithData(nil, data as CFData), chain.count < 32
      else { throw RDPError.certificate }
      if !chain.contains(where: { CFEqual($0, cert) }) { chain.append(cert) }
    }
    var trust: SecTrust?
    guard let leaf = chain.first,
      SecTrustCreateWithCertificates(
        chain as CFArray,
        SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess, let trust
    else { throw RDPError.certificate }
    self.host = host
    SecTrustSetNetworkFetchAllowed(trust, false)
    trusted = SecTrustEvaluateWithError(trust, nil)
    fingerprint = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
      .map { String(format: "%02X", $0) }.joined(separator: ":")
  }
}

// An unlinked POSIX object lives only as long as the two mappings. Passing
// its descriptor at launch avoids a shared filesystem path or a global ID.
private final class SharedFrames: @unchecked Sendable {
  static let stride = 64 * 1024 * 1024
  static let count = 3
  let descriptor: FileHandle
  let base: UnsafeMutableRawPointer
  private let lock = NSLock()
  private var live = Set<Int>()
  private var latest: CGImage?
  private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

  init() throws {
    let name = "/yc-" + UUID().uuidString.prefix(24)
    let fd = yc_create_shared_frames(String(name))
    guard fd >= 0 else { throw RDPError.helper }
    descriptor = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let length = Self.stride * Self.count
    guard shm_unlink(String(name)) == 0, ftruncate(fd, off_t(length)) == 0,
      let pointer = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), pointer != MAP_FAILED
    else { throw RDPError.helper }
    base = pointer
  }
  deinit { munmap(base, Self.stride * Self.count) }

  // Keep the memory alive until Core Animation releases its last image
  // reference. The helper will not touch this slot until it gets the ACK.
  private final class Lease {
    let release: () -> Void
    init(_ release: @escaping () -> Void) { self.release = release }
    deinit { release() }
  }
  func offer(_ packet: Data, ack: @escaping (UInt16) -> Void) throws -> Bool {
    let slot = Int(packet.number(0, UInt16.self))
    let w = Int(packet.number(2, UInt16.self))
    let h = Int(packet.number(4, UInt16.self))
    guard slot < Self.count, (1...8192).contains(w), (1...8192).contains(h),
      w * h * 4 <= Self.stride, lock.withLock({ live.insert(slot).inserted })
    else { throw RDPError.protocolError }
    let lease = Unmanaged.passRetained(
      Lease { [self] in
        _ = lock.withLock { live.remove(slot) }
        ack(UInt16(slot))
      })
    guard
      let provider = CGDataProvider(
        dataInfo: lease.toOpaque(),
        data: base.advanced(by: slot * Self.stride), size: w * h * 4,
        releaseData: { info, _, _ in
          if let info { Unmanaged<Lease>.fromOpaque(info).release() }
        })
    else {
      lease.release()
      throw RDPError.protocolError
    }
    let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    guard
      let image = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: w * 4, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: layout),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw RDPError.protocolError }
    // Drop superseded snapshots outside the lock since release can re-enter.
    var previous: CGImage? = image
    lock.withLock { swap(&latest, &previous) }
    return previous == nil
  }
  func take() -> CGImage? {
    lock.withLock {
      defer { latest = nil }
      return latest
    }
  }
}
private func readPacket(_ pipe: FileHandle, _ count: Int) throws -> Data {
  var bytes = Data()
  while bytes.count < count {
    guard let part = try pipe.read(upToCount: count - bytes.count), !part.isEmpty else {
      throw RDPError.protocolError
    }
    bytes.append(part)
  }
  return bytes
}

@MainActor public final class RDPSession {
  public var challenge: (RDPCertificate) -> Void = { _ in }
  public var authenticated: () -> Void = {}
  public var frame: (CGImage) -> Void = { _ in }
  public var displayControl: (Bool) -> Void = { _ in }
  public var resizeRejected: () -> Void = {}
  public var cursor: (RDPCursor) -> Void = { _ in }
  public private(set) var canResize = false
  public private(set) var currentCursor: RDPCursor = .arrow
  public var ended: (RDPError) -> Void = { _ in }
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  private let writer = DispatchQueue(label: "app.yaochuang.rdp.write")
  private var deadline: Task<Void, Never>?
  private var closed = false
  private var waiting = false
  private var connected = false
  private var size = CGSize.zero
  private var keyboard = RDPInput()
  private var pendingLayout: RDPLayout?
  public init() {}

  public func start(
    _ address: RDPAddress, login: RDPLogin, resolution: RDPSize, accelerated: Bool = true,
    initialLayout: RDPLayout? = nil, executable: URL
  )
    throws
  {
    guard !closed, process.executableURL == nil else { throw RDPError.helper }
    process.executableURL = executable
    process.standardInput = input
    process.standardOutput = output
    let frames = try SharedFrames()
    process.standardError = frames.descriptor
    process.environment = [
      "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
      "OPENSSL_CONF": "/dev/null", "WLOG_LEVEL": "OFF",
    ]
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    do { try process.run() } catch { throw RDPError.helper }
    try? frames.descriptor.close()
    write(login.packet(address.endpoint, size: initialLayout ?? resolution.layout(points: CGSize(width: 1280, height: 800), backing: 2), accelerated: accelerated))
    limit(30)
    let host = address.endpoint.host
    let reader = output.fileHandleForReading
    DispatchQueue.global(qos: .userInitiated).async { [weak self, frames] in
      defer { try? reader.close() }
      var sawCert = false
      var ready = false
      do {
        while true {
          let header = try readPacket(reader, 5)
          let count = Int(header.number(1, UInt32.self))
          switch header[0] {
          case 67 where !sawCert && (1...262144).contains(count):
            sawCert = true
            let cert = try RDPCertificate(pem: readPacket(reader, count), host: host)
            DispatchQueue.main.async { [weak self] in self?.verify(cert) }
          case 82 where sawCert && !ready && count == 0:
            ready = true
            DispatchQueue.main.async { [weak self] in self?.beginFrames() }
          case 68, 88, 70:
            guard ready && count == 0 else { throw RDPError.protocolError }
            let kind = header[0]
            DispatchQueue.main.async { [weak self] in
              guard let self, !self.closed else { return }
              if kind == 70 { self.resizeRejected(); return }
              self.canResize = kind == 68
              self.displayControl(self.canResize)
              if self.canResize, let layout = self.pendingLayout {
                self.pendingLayout = nil
                self.resize(layout)
              }
            }
          case 80 where ready && count <= 8 + 384*384*4:
            let pointer = try RDPCursor(readPacket(reader, count))
            DispatchQueue.main.async { [weak self] in
              guard let self, !self.closed else { return }
              self.currentCursor = pointer
              self.cursor(pointer)
            }
          case 77 where ready && count == 6:
            let schedule = try frames.offer(readPacket(reader, count)) { [weak self] slot in
              DispatchQueue.main.async { [weak self] in
                self?.write(Data([0, 3, 0, UInt8(slot), 0, 0, 0, 0]))
              }
            }
            if schedule {
              DispatchQueue.main.async { [weak self] in
                let image = frames.take()
                if let image { self?.display(image) }
              }
            }
          case 69 where count == 1:
            throw RDPError.remote(try readPacket(reader, 1)[0])
          default: throw RDPError.protocolError
          }
        }
      } catch {
        let failure = error as? RDPError ?? .protocolError
        DispatchQueue.main.async { [weak self] in self?.finish(failure) }
      }
    }
  }
  private func write(_ data: Data) {
    guard !closed, !data.isEmpty else { return }
    let file = input.fileHandleForWriting
    writer.async { [weak self] in
      do { try file.write(contentsOf: data) } catch {
        DispatchQueue.main.async { [weak self] in self?.finish(.protocolError) }
      }
    }
  }
  private func limit(_ seconds: Int) {
    deadline?.cancel()
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      if !Task.isCancelled { self?.finish(.timeout) }
    }
  }
  private func verify(_ cert: RDPCertificate) {
    guard !closed else { return }
    waiting = true
    if cert.trusted {
      respond(allow: true)
    } else {
      limit(60)
      challenge(cert)
    }
  }
  public func respond(allow: Bool) {
    guard waiting && !closed else { return }
    waiting = false
    guard allow else {
      finish(.certificate)
      return
    }
    limit(30)
    write(Data([1]))
  }
  private func beginFrames() {
    guard !closed && !waiting else { return }
    connected = true
    authenticated()
  }
  private func display(_ image: CGImage) {
    guard !closed, connected else { return }
    deadline?.cancel()
    size = CGSize(width: image.width, height: image.height)
    frame(image)
  }
  public func send(_ event: ControlEvent) {
    guard connected && !closed && size.width > 0 else { return }
    write(keyboard.message(event, size: size))
  }
  public func resize(_ layout: RDPLayout) {
    guard connected, !closed else { return }
    guard canResize else { pendingLayout = layout; return }
    var data = Data()
    for n in [4, layout.width, layout.height, layout.scale] { data.appendNumber(UInt16(n)) }
    write(data)
  }
  public func secureAttention() {
    guard connected && !closed else { return }
    send(ControlEvent(.release))
    write(RDPInput.secureAttention)
  }
  private func finish(_ error: RDPError) {
    guard !closed else { return }
    close()
    ended(error)
  }
  public func close() {
    guard !closed else { return }
    closed = true
    deadline?.cancel()
    let pipe = input.fileHandleForWriting
    writer.async { try? pipe.close() }
    let task = process
    // Give a connected peer time to see key releases and a clean disconnect.
    if task.isRunning {
      DispatchQueue.global().asyncAfter(deadline: .now() + (connected ? 0.4 : 0)) {
        if task.isRunning { task.terminate() }
      }
    }
  }
}
