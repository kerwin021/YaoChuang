import Foundation
import Network

public struct Invitation {
  public static let scheme = "yaochuang://"
  public static let service = "_yaochuang._tcp."
  public let address: Address
  public let code: String
  public var link: String { Self.scheme + address.id + "#" + code }

  public static func generate() -> String {
    String(format: "%04d", Int.random(in: 0...9999))
  }
  public static func isValid(_ code: String) -> Bool {
    code.utf8.count == 4 && code.utf8.allSatisfy { (48...57).contains($0) }
  }
  public init(_ value: String, code: String = "") throws {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix(Self.scheme) {
      let fields = text.dropFirst(Self.scheme.count).split(
        separator: "#", omittingEmptySubsequences: false)
      guard fields.count == 2 else { throw AddressError.host }
      address = try Address(String(fields[0]))
      self.code = String(fields[1])
    } else {
      address = try Address(text)
      self.code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard Self.isValid(self.code) else { throw LinkError.code }
  }

  public static func parameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 8
    return NWParameters(tls: nil, tcp: tcp)
  }
}

public enum LinkError: LocalizedError {
  case code, closed, invalid, timeout, network, denied, permission
  public var errorDescription: String? {
    switch self {
    case .code: return "邀请码无效，请核对被控端的 4 位数字。"
    case .closed: return "对方已断开连接。"
    case .invalid: return "数据格式不兼容，请确认两端遥窗版本一致。"
    case .timeout: return "连接超时，请检查网络或重新共享。"
    case .network: return "连接失败，请确认地址、网络及对方共享状态。"
    case .denied: return "共享请求已取消或未获同意。"
    case .permission: return "请在系统设置中允许遥窗访问本地网络。"
    }
  }
}

public enum Packet: UInt8 {
  case request = 1
  case accepted, rejected, video, input, ping, pong, ack, sync, quality, stop
  var maxLength: Int {
    switch self {
    case .video: return 12 * 1024 * 1024
    case .input: return 512
    default: return 32
    }
  }
}

extension Data {
  mutating func appendNumber<T: FixedWidthInteger>(_ value: T) {
    var n = value.bigEndian
    Swift.withUnsafeBytes(of: &n) { append(contentsOf: $0) }
  }
  func number<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
    withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
  }
}

// All state, including the framing parser and callbacks, runs on the main queue.
@MainActor public final class Channel {
  public let connection: NWConnection
  public var ready: () -> Void = {}
  public var received: (Packet, Data) -> Void = { _, _ in }
  public var ended: (LinkError) -> Void = { _ in }
  public var latency: (Int) -> Void = { _ in }
  private var timer: Task<Void, Never>?
  private var lastRead = ProcessInfo.processInfo.systemUptime
  private var closed = false
  private var active = false
  private var buffer = Data()
  private var inflight = 0

  private var pairing: Pairing?
  private var keys: SessionKeys?
  private let host: Bool

  private init(_ connection: NWConnection, code: String, host: Bool) {
    self.connection = connection
    self.host = host
    pairing = try? Pairing(code: code, host: host)
  }
  public convenience init(_ connection: NWConnection, code: String) {
    self.init(connection, code: code, host: true)
  }
  public convenience init(_ ticket: Invitation) {
    self.init(
      NWConnection(
        host: .init(ticket.address.host), port: .init(rawValue: ticket.address.port)!,
        using: Invitation.parameters()), code: ticket.code, host: false)
  }

  private func handshake() {
    guard let pairing else {
      close(.invalid)
      return
    }
    sendHandshake(pairing.hello)
    receiveHandshake(Pairing.helloLength) { [weak self] hello in
      guard let self, let pairing = self.pairing else { return }
      self.pairing = nil
      do {
        let keys = try pairing.exchange(hello)
        // The viewer proves knowledge of the PIN before the host replies.
        if !self.host { self.sendHandshake(keys.proof) }
        self.receiveHandshake(Pairing.proofLength) { [weak self] proof in
          guard let self else { return }
          guard keys.verify(proof) else {
            self.close(.code)
            return
          }
          if self.host { self.sendHandshake(keys.proof) }
          self.keys = keys
          self.active = true
          self.lastRead = ProcessInfo.processInfo.systemUptime
          self.ready()
          self.read()
        }
      } catch { self.close(error as? LinkError ?? .invalid) }
    }
  }

  private func sendHandshake(_ data: Data) {
    connection.send(
      content: data,
      completion: .contentProcessed { [weak self] error in
        MainActor.assumeIsolated { if error != nil { self?.close(.closed) } }
      })
  }
  private func receiveHandshake(_ size: Int, then: @escaping (Data) -> Void) {
    connection.receive(minimumIncompleteLength: size, maximumLength: size) {
      [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        guard let self, !self.closed else { return }
        guard let data, data.count == size else {
          self.close(size == Pairing.proofLength ? .code : .invalid)
          return
        }
        then(data)
      }
    }
  }

  public func start() {
    connection.stateUpdateHandler = { [weak self] state in
      MainActor.assumeIsolated {
        guard let self, !self.closed else { return }
        switch state {
        case .ready:
          self.handshake()
        case .waiting(let error), .failed(let error):
          if self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            self.close(.permission)
          } else if case .failed = state {
            self.close(.network)
          } else if case .posix(.ECONNREFUSED) = error {
            self.close(.network)
          }
        case .cancelled: self.close(.closed)
        default: break
        }
      }
    }
    connection.start(queue: .main)
    timer = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !self.closed else { return }
        if ProcessInfo.processInfo.systemUptime - self.lastRead > 12 {
          self.close(.timeout)
          return
        }
        if self.active {
          var stamp = Data()
          stamp.appendNumber(DispatchTime.now().uptimeNanoseconds)
          self.send(.ping, stamp)
        }
      }
    }
  }

  public func send(_ kind: Packet, _ content: Data = Data(), completion: (() -> Void)? = nil) {
    guard !closed, active, let keys else { return }
    guard content.count <= kind.maxLength, inflight < 600 else {
      close(.invalid)
      return
    }
    var header = Data([kind.rawValue])
    header.appendNumber(UInt32(content.count))
    guard let wire = try? keys.seal(content, header: header) else {
      close(.invalid)
      return
    }
    inflight += 1
    connection.send(
      content: wire,
      completion: .contentProcessed { [weak self] error in
        MainActor.assumeIsolated {
          guard let self, !self.closed else { return }
          self.inflight -= 1
          if error != nil { self.close(.closed) } else { completion?() }
        }
      })
  }

  private func read() {
    guard !closed else { return }
    connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
      [weak self] bytes, _, finished, error in
      MainActor.assumeIsolated {
        guard let self, !self.closed else { return }
        if let bytes, !bytes.isEmpty {
          self.buffer.append(bytes)
          while self.buffer.count >= 5, !self.closed {
            guard let type = Packet(rawValue: self.buffer.first!) else {
              self.close(.invalid)
              return
            }
            let size = Int(self.buffer.number(1, UInt32.self))
            guard size <= type.maxLength else {
              self.close(.invalid)
              return
            }
            let total = 5 + size + SessionKeys.tagLength
            guard self.buffer.count >= total else { break }
            guard let keys = self.keys,
              let body = try? keys.open(
                self.buffer.prefix(total).dropFirst(5), header: self.buffer.prefix(5))
            else {
              self.close(.invalid)
              return
            }
            self.buffer.removeFirst(total)
            self.lastRead = ProcessInfo.processInfo.systemUptime
            if type == .ping {
              self.send(.pong, body)
            } else if type == .pong, size == 8 {
              let now = DispatchTime.now().uptimeNanoseconds
              let start = body.number(0, UInt64.self)
              if now >= start { self.latency(Int((now - start) / 1_000_000)) }
            } else {
              self.received(type, body)
            }
          }
        }
        if finished || error != nil { self.close(.closed) } else { self.read() }
      }
    }
  }

  public func close(_ error: LinkError = .closed) {
    guard !closed else { return }
    closed = true
    pairing = nil
    keys = nil
    timer?.cancel()
    connection.stateUpdateHandler = nil
    connection.cancel()
    ended(error)
    ready = {}
    ended = { _ in }
    received = { _, _ in }
    latency = { _ in }
  }
}
