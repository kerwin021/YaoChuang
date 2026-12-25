import CommonCrypto
import CoreGraphics
import Foundation
import Network

public struct VNCAddress: Identifiable, Equatable, Sendable {
  public static let service = "_rfb._tcp."
  public let endpoint: Address
  public var id: String { "vnc://" + endpoint.formatted(defaultPort: 5900) }
  public init(_ text: String) throws {
    var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.lowercased().hasPrefix("vnc://") { raw.removeFirst(6) }
    endpoint = try Address(raw, defaultPort: 5900)
  }
}

public enum VNCError: LocalizedError {
  case invalid, authentication, unavailable, noPasswordMode, badPassword, tooLarge, disconnect,
    timeout, permission
  public var errorDescription: String? {
    switch self {
    case .invalid: return "无法识别共享画面，请检查 VNC 地址和端口。"
    case .noPasswordMode: return "请在对方的屏幕共享设置中开启 VNC 密码控制。"
    case .authentication: return "VNC 认证失败，请核对独立的 VNC 密码。"
    case .badPassword: return "请填写 1 至 8 位可打印的英文字符、数字或符号。"
    case .unavailable: return "无法连接，请确认对方已开启屏幕共享且网络互通。"
    case .tooLarge: return "远端桌面过大，请降低分辨率或减少显示器数量。"
    case .disconnect: return "对方已结束 VNC 连接。"
    case .timeout: return "未收到桌面，请检查对方共享设置和网络。"
    case .permission: return "请在「隐私与安全性 → 本地网络」中允许遥窗。"
    }
  }
}

// Standard VNC authentication only. Never request a macOS account password.
private final class VNCLogin {
  private var key: [UInt8]
  init(_ password: String) throws {
    let bytes = Array(password.utf8)
    guard (1...8).contains(bytes.count), bytes.allSatisfy({ (32...126).contains($0) }) else {
      throw VNCError.badPassword
    }
    key = bytes.map { byte in
      var reversed: UInt8 = 0
      for bit in 0..<8 { reversed = (reversed << 1) | ((byte >> bit) & 1) }
      return reversed
    }
    key += repeatElement(0, count: 8 - key.count)
  }
  func clear() {
    _ = key.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
    key.removeAll()
  }
  deinit { clear() }
  func respond(_ challenge: Data) throws -> Data {
    guard challenge.count == 16, key.count == 8 else { throw VNCError.invalid }
    defer { clear() }
    var output = Data(count: 16)
    var count = 0
    let result = output.withUnsafeMutableBytes { dst in
      challenge.withUnsafeBytes { src in
        key.withUnsafeBytes { secret in
          CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
            secret.baseAddress, 8, nil, src.baseAddress, 16, dst.baseAddress, 16, &count)
        }
      }
    }
    guard result == kCCSuccess, count == 16 else { throw VNCError.authentication }
    return output
  }
}

@MainActor public final class VNCSession {
  private let connection: NWConnection
  private let login: VNCLogin
  private var readerTask: Task<Void, Never>?
  private var timeout: Task<Void, Never>?
  private var closed = false
  private var input = VNCInput()
  private var size = CGSize.zero
  public var frame: (CGImage) -> Void = { _ in }
  public var ended: (VNCError) -> Void = { _ in }
  public var authenticated: () -> Void = {}

  public init(_ target: VNCAddress, password: String) throws {
    login = try VNCLogin(password)
    let options = NWProtocolTCP.Options()
    options.noDelay = true
    options.enableKeepalive = true
    options.keepaliveIdle = 20
    options.keepaliveInterval = 5
    options.keepaliveCount = 3
    connection = NWConnection(
      host: .init(target.endpoint.host), port: .init(rawValue: target.endpoint.port)!,
      using: NWParameters(tls: nil, tcp: options))
  }
  public func start() {
    guard !closed, readerTask == nil else { return }
    connection.stateUpdateHandler = { [weak self] state in
      Task { @MainActor in
        guard let self, !self.closed else { return }
        switch state {
        case .waiting(let error), .failed(let error):
          if self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            self.close(.permission)
          } else if case .posix(.ECONNREFUSED) = error {
            self.close(.unavailable)
          } else if case .failed = state {
            self.close(.unavailable)
          }
        default: break
        }
      }
    }
    connection.start(queue: DispatchQueue(label: "app.yaochuang.vnc", qos: .userInitiated))
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(22))
      if !Task.isCancelled { self?.close(.timeout) }
    }
    let reader = RFBReader(connection: connection)
    let login = self.login
    // Async reader + framebuffer decoding run off the main actor. Only present complete updates.
    readerTask = Task { [weak self] in
      do {
        try await reader.handshake(login)
        guard self?.closed == false else { return }
        self?.authenticated()
        while !Task.isCancelled {
          let image = try await reader.nextFrame()
          guard let self, !self.closed else { return }
          self.timeout?.cancel()
          self.size = CGSize(width: image.width, height: image.height)
          self.frame(image)
        }
      } catch { self?.close((error as? VNCError) ?? .disconnect) }
    }
  }
  public func send(_ event: ControlEvent) {
    guard !closed, size.width > 0 else { return }
    let data = input.message(event, size: size)
    if !data.isEmpty { connection.send(content: data, completion: .idempotent) }
  }
  public func close(_ reason: VNCError? = nil) {
    guard !closed else { return }
    closed = true
    timeout?.cancel()
    readerTask?.cancel()
    connection.stateUpdateHandler = nil
    connection.cancel()
    if let reason { ended(reason) }
    ended = { _ in }
    frame = { _ in }
    authenticated = {}
  }
}

// Only one outstanding receive and framebuffer mutation per connection.
final class RFBReader {
  let connection: NWConnection
  private var buffered = Data()
  private var eof = false
  let display = VNCFramebuffer()
  init(connection: NWConnection) { self.connection = connection }
  func read(_ length: Int) async throws -> Data {
    guard length >= 0, length <= 160 * 1024 * 1024 else { throw VNCError.invalid }
    if length == 0 { return Data() }
    while buffered.count < length {
      try Task.checkCancellation()
      if eof { throw VNCError.disconnect }
      let requested = min(length - buffered.count, 256 * 1024)
      let (chunk, final): (Data, Bool) = try await withCheckedThrowingContinuation { done in
        connection.receive(minimumIncompleteLength: requested, maximumLength: 256 * 1024) {
          data, _, complete, error in
          guard let data, !data.isEmpty else {
            done.resume(throwing: VNCError.disconnect)
            return
          }
          done.resume(returning: (data, complete || error != nil))
        }
      }
      eof = final
      buffered.append(chunk)
    }
    let bytes = Data(buffered.prefix(length))
    buffered.removeFirst(length)
    return bytes
  }
  func send(_ bytes: Data) { connection.send(content: bytes, completion: .idempotent) }
  fileprivate func handshake(_ login: VNCLogin) async throws {
    defer { login.clear() }
    let banner = String(decoding: try await read(12), as: UTF8.self)
    let version: Int
    switch banner {
    case "RFB 003.889\n", "RFB 003.008\n": version = 8
    case "RFB 003.007\n": version = 7
    case "RFB 003.003\n": version = 3
    default: throw VNCError.invalid
    }
    send(Data("RFB 003.00\(version)\n".utf8))
    if version == 3 {
      guard try await read(4).number(0, UInt32.self) == 2 else { throw VNCError.noPasswordMode }
    } else {
      let count = Int(try await read(1)[0])
      guard count > 0, try await read(count).contains(2) else { throw VNCError.noPasswordMode }
      send(Data([2]))
    }
    send(try login.respond(try await read(16)))
    guard try await read(4).number(0, UInt32.self) == 0 else { throw VNCError.authentication }
    send(Data([1]))
    let info = try await read(24)
    try display.resize(info.u16(0), info.u16(2))
    let nameLength = Int(info.number(20, UInt32.self))
    guard nameLength <= 65536 else { throw VNCError.invalid }
    _ = try await read(nameLength)
    // 32 bits per pixel, BGRX little-endian, 24 bits of colour.
    var settings = Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
    let formats: [Int32] = [1, 6, 5, 0, -223, -224]
    settings.append(contentsOf: [2, 0, 0, UInt8(formats.count)])
    for item in formats { settings.appendNumber(item) }
    send(settings)
    request(full: true)
  }

  private func request(full: Bool) {
    var data = Data([3, full ? 0 : 1, 0, 0, 0, 0])
    data.appendNumber(UInt16(display.width))
    data.appendNumber(UInt16(display.height))
    send(data)
  }
  func nextFrame() async throws -> CGImage {
    while !Task.isCancelled {
      let kind = try await read(1)[0]
      switch kind {
      case 0:
        let count = try await read(3).u16(1)
        var changed = false
        var resized = false
        var budget = 64 * 1024 * 1024
        for _ in 0..<count {
          let header = try await read(12)
          let rect = VNCRect(header.u16(0), header.u16(2), header.u16(4), header.u16(6))
          let encoding = header.number(8, Int32.self)
          if encoding == -224 { break }
          if encoding == -223 {
            try display.resize(rect.w, rect.h)
            resized = true
            continue
          }
          budget -= rect.w * rect.h
          guard display.valid(rect), budget >= 0 else { throw VNCError.invalid }
          switch encoding {
          case 0: try display.draw(try await read(rect.w * rect.h * 4), in: rect)
          case 1:
            let src = try await read(4)
            try display.copy(rect, from: src.u16(0), src.u16(2))
          case 5: try await hextile(rect)
          case 6:
            let length = Int(try await read(4).number(0, UInt32.self))
            guard length > 0, length <= rect.w * rect.h * 5 + 65536 else { throw VNCError.invalid }
            try display.inflate(try await read(length), in: rect)
          default: throw VNCError.invalid
          }
          changed = true
        }
        request(full: resized)
        if changed && !resized { return try display.image() }
      case 1:
        let count = try await read(5).u16(3)
        _ = try await read(count * 6)
      case 2: break
      case 3:
        let len = Int(try await read(7).number(3, UInt32.self))
        guard len <= 4 * 1024 * 1024 else { throw VNCError.invalid }
        _ = try await read(len)
      default: throw VNCError.invalid
      }
    }
    throw VNCError.disconnect
  }
}

extension Data {
  func u16(_ index: Int) -> Int { Int(number(index, UInt16.self)) }
}
