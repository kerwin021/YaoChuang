import CCryptoBoringSSL
import CryptoKit
import Foundation

// One BoringSSL SPAKE2 context per TCP connection. Never use the four digits
// as a traffic key. Bind both roles to this version of the wire protocol.
final class Pairing {
  static let prefix = Data("YC03".utf8)
  static let helloLength = prefix.count + Int(SPAKE2_MAX_MSG_SIZE)
  static let proofLength = SHA256.byteCount
  private let context: OpaquePointer
  let hello: Data
  let host: Bool

  init(code: String, host: Bool) throws {
    guard Invitation.isValid(code) else { throw LinkError.code }
    self.host = host
    let viewer = Array("yaochuang/3/viewer".utf8)
    let sharer = Array("yaochuang/3/host".utf8)
    let local = host ? sharer : viewer
    let remote = host ? viewer : sharer
    guard
      let ctx = CCryptoBoringSSL_SPAKE2_CTX_new(
        host ? spake2_role_bob : spake2_role_alice, local, local.count, remote, remote.count)
    else { throw LinkError.invalid }
    let pin = Array(code.utf8)
    let capacity = Int(SPAKE2_MAX_MSG_SIZE)
    var message = [UInt8](repeating: 0, count: capacity)
    var count = 0
    guard
      CCryptoBoringSSL_SPAKE2_generate_msg(ctx, &message, &count, capacity, pin, pin.count) == 1,
      count == capacity
    else {
      CCryptoBoringSSL_SPAKE2_CTX_free(ctx)
      throw LinkError.invalid
    }
    context = ctx
    hello = Self.prefix + Data(message)
  }
  deinit { CCryptoBoringSSL_SPAKE2_CTX_free(context) }

  func exchange(_ other: Data) throws -> SessionKeys {
    guard other.count == Self.helloLength, other.starts(with: Self.prefix) else {
      throw LinkError.invalid
    }
    let peer = Array(other.dropFirst(Self.prefix.count))
    let capacity = Int(SPAKE2_MAX_KEY_SIZE)
    var secret = [UInt8](repeating: 0, count: capacity)
    defer {
      secret.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
    }
    var count = 0
    guard
      CCryptoBoringSSL_SPAKE2_process_msg(context, &secret, &count, capacity, peer, peer.count)
        == 1,
      count == capacity
    else { throw LinkError.code }
    let transcript = host ? other + hello : hello + other
    return SessionKeys(secret: SymmetricKey(data: secret), transcript: transcript, host: host)
  }
}

final class SessionKeys {
  private let outgoing: SymmetricKey
  private let incoming: SymmetricKey
  private var sent: UInt64 = 0
  private var received: UInt64 = 0
  let proof: Data
  private let verifyKey: SymmetricKey
  private let transcript: Data

  init(secret: SymmetricKey, transcript: Data, host: Bool) {
    self.transcript = transcript
    func derive(_ purpose: String) -> SymmetricKey {
      HKDF<SHA256>.deriveKey(
        inputKeyMaterial: secret, salt: transcript,
        info: Data("yaochuang/3/\(purpose)".utf8), outputByteCount: 32)
    }
    let local = host ? "host" : "viewer"
    let peer = host ? "viewer" : "host"
    outgoing = derive(local + "/stream")
    incoming = derive(peer + "/stream")
    proof = Data(HMAC<SHA256>.authenticationCode(for: transcript, using: derive(local + "/proof")))
    verifyKey = derive(peer + "/proof")
  }

  func verify(_ peerProof: Data) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(peerProof, authenticating: transcript, using: verifyKey)
  }

  // Each direction has its own key and strictly ordered nonce sequence.
  // Authenticate the packet type and length too, even on empty packets.
  private func nonce(_ index: UInt64) throws -> AES.GCM.Nonce {
    guard index < UInt64.max else { throw LinkError.invalid }
    var bytes = Data(repeating: 0, count: 4)
    bytes.appendNumber(index)
    return try AES.GCM.Nonce(data: bytes)
  }
  func seal(_ content: Data, header: Data) throws -> Data {
    let box = try AES.GCM.seal(content, using: outgoing, nonce: nonce(sent), authenticating: header)
    sent += 1
    return header + box.ciphertext + box.tag
  }
  static let tagLength = 16
  func open(_ body: Data, header: Data) throws -> Data {
    let box = try AES.GCM.SealedBox(
      nonce: nonce(received),
      ciphertext: body.dropLast(Self.tagLength), tag: body.suffix(Self.tagLength))
    let data = try AES.GCM.open(box, using: incoming, authenticating: header)
    received += 1
    return data
  }
}

// Accessed serially by the host on the main actor. Check the deadline again
// on a valid request in case the app was suspended while it was pending.
public struct InvitationWindow {
  public static let lifetime: Duration = .seconds(180)
  public static let attemptLimit = 3
  public private(set) var code = Invitation.generate()
  public private(set) var remaining = attemptLimit
  private let deadline: ContinuousClock.Instant
  public init(now: ContinuousClock.Instant = .now) {
    deadline = now + Self.lifetime
  }
  public mutating func fail() {
    remaining = max(0, remaining - 1)
    if remaining == 0 { code = "" }
  }
  public mutating func consume(now: ContinuousClock.Instant = .now) -> Bool {
    defer { code = "" }
    return !code.isEmpty && now < deadline
  }
}
