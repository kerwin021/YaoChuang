import Foundation
import Network

public enum AddressError: LocalizedError {
  case host, port, credentials

  public var errorDescription: String? {
    switch self {
    case .host: return "请输入 IP 地址、主机名或完整的连接地址。"
    case .port: return "端口应为 1 到 65535 之间的数字。"
    case .credentials: return "请从地址中移除账号或密码。"
    }
  }
}

public struct Address: Hashable, Identifiable, Sendable {
  public let host: String
  public let port: UInt16

  public init(_ input: String, defaultPort: UInt16 = 49580) throws {
    var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)

    if raw.hasSuffix("/") { raw.removeLast() }
    if raw.contains("@") { throw AddressError.credentials }
    guard !raw.isEmpty, raw.utf8.count <= 262, raw.utf8.allSatisfy({ (33...126).contains($0) }),
      raw.rangeOfCharacter(
        from: CharacterSet(charactersIn: "/?#%\\").union(.whitespacesAndNewlines)) == nil
    else { throw AddressError.host }

    var name = raw
    var suffix: Substring?
    if raw.first == "[" {
      guard let end = raw.firstIndex(of: "]") else { throw AddressError.host }
      name = String(raw[raw.index(after: raw.startIndex)..<end])
      guard IPv6Address(name) != nil else { throw AddressError.host }
      let rest = raw[raw.index(after: end)...]
      if !rest.isEmpty {
        guard rest.first == ":" else { throw AddressError.host }
        suffix = rest.dropFirst()
      }
    } else if raw.filter({ $0 == ":" }).count == 1, let colon = raw.firstIndex(of: ":") {
      name = String(raw[..<colon])
      suffix = raw[raw.index(after: colon)...]
    }

    if let suffix {
      guard suffix.allSatisfy({ $0.isASCII && $0.isNumber }),
        let number = UInt16(suffix), number != 0
      else { throw AddressError.port }
      port = number
    } else {
      guard defaultPort > 0 else { throw AddressError.port }
      port = defaultPort
    }

    if IPv6Address(name) != nil {
      var ip = in6_addr()
      var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      guard inet_pton(AF_INET6, name, &ip) == 1,
        inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil
      else {
        throw AddressError.host
      }
      host = String(cString: buffer)
    } else {
      if name.last == "." { name.removeLast() }
      let labels = name.split(separator: ".", omittingEmptySubsequences: false)
      guard !name.isEmpty, name.utf8.count <= 253,
        labels.allSatisfy({ label in
          (1...63).contains(label.count) && label.first != "-" && label.last != "-"
            && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        })
      else { throw AddressError.host }
      if name.allSatisfy({ $0.isNumber || $0 == "." }) && IPv4Address(name) == nil {
        throw AddressError.host
      }
      host = name.lowercased()
    }
  }

  public var id: String { formatted(defaultPort: 49580) }
  public func formatted(defaultPort: UInt16) -> String {
    let literal = host.contains(":") ? "[\(host)]" : host
    return port == defaultPort ? literal : "\(literal):\(port)"
  }

}

public struct Recent: Codable, Identifiable, Equatable {
  public let id: String
  public var name: String?

  public static func adding(_ address: Address, name: String?, to previous: [Self]) -> [Self] {
    adding(id: address.id, name: name, to: previous)
  }
  public static func adding(id: String, name: String?, to previous: [Self]) -> [Self] {
    let old = previous.first { $0.id == id }
    let new = Self(id: id, name: name ?? old?.name)
    return [new] + previous.filter { $0.id != id }.prefix(9)
  }
}
