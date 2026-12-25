import ConnectionKit
import Foundation
import Network

func equal<T: Equatable>(_ a: T, _ b: T, line: Int = #line) {
  precondition(a == b, "Line \(line): \(a) != \(b)")
}

@main @MainActor
struct Checks {
  static func main() async throws {
    if CommandLine.arguments.contains("--rdp-test") {
      try await RDPChecks.run()
      return
    }
    if CommandLine.arguments.contains("--loopback") {
      let host = Loopback()
      try await host.run()
      return
    }
    let test = VNCTests()
    if CommandLine.arguments.contains("--vnc-preview") {
      try await test.run(preview: true)
      return
    }
    try await test.run()
    testUpdateGate()
    let runner = Self()
    try await DisplayTests.check()
    try RDPChecks.validate()
    try runner.testAddresses()
    runner.testRejectsInvalidInput()
    try runner.testRecency()
    for _ in 0..<1000 { precondition(Invitation.isValid(Invitation.generate())) }
    for code in ["0000", "0042", "1234", "9999"] {
      let link = try Invitation("mac.local", code: code)
      equal(try Invitation(link.link).code, code)
      equal(try Invitation("mac.local", code: " " + code + "\n").code, code)
    }
    for bad in ["", "123", "12345", "000a", "12 3", "１２３４", "abcdefghijklmnopqrstuv"] {
      precondition((try? Invitation("mac.local", code: bad)) == nil)
      precondition((try? Invitation("yaochuang://mac.local#" + bad)) == nil)
    }
    let now = ContinuousClock.now
    var invite = InvitationWindow(now: now)
    invite.fail()
    invite.fail()
    equal(invite.remaining, 1)
    precondition(invite.consume(now: now + .seconds(179)))
    precondition(invite.code.isEmpty && !invite.consume(now: now))
    var locked = InvitationWindow(now: now)
    for _ in 0..<3 { locked.fail() }
    precondition(locked.code.isEmpty && !locked.consume(now: now))
    var expired = InvitationWindow(now: now)
    precondition(!expired.consume(now: now + .seconds(180)))
    print("PASS: 4-digit codes, leading zeros, links, one-use, 3 failures and 3-minute expiry")
    await testLink(wrong: false)
    await testLink(wrong: true)
    print(
      "PASS: addresses, history, one-time invitations, encrypted transfer, incorrect-key rejection")
  }
  static func testUpdateGate() {
    let gate = UpdateGate()
    var installed = 0
    for state in 0..<16 {
      let blocked = UpdateGate.blocked(
        connecting: state & 1 != 0, viewing: state & 2 != 0,
        login: state & 4 != 0, sharing: state & 8 != 0)
      equal(blocked, state != 0)
    }
    precondition(!gate.postpone(ifBlocked: false) { installed += 1 })
    precondition(gate.postpone(ifBlocked: true) { installed += 1 })
    gate.resumeIfIdle(blocked: true)
    equal(installed, 0)
    gate.resumeIfIdle(blocked: false)
    gate.resumeIfIdle(blocked: false)
    equal(installed, 1)
    print("PASS: update deferral for login, connecting, viewing and sharing, single resume")
  }

  func testAddresses() throws {
    for (input, expected) in [
      ("  Studio.local.:49580/\n", "studio.local"),
      ("192.168.1.123:5999", "192.168.1.123:5999"),
      ("Studio", "studio"),
      ("[fd00::aa]:5901", "[fd00::aa]:5901"),
      ("2001:db8::1", "[2001:db8::1]"),
      ("127.0.0.1", "127.0.0.1"),
    ] {
      let address = try Address(input)
      equal(address.id, expected)

      equal(try Address(address.id), address)
    }
  }

  func testRejectsInvalidInput() {
    for input in [
      "", "vnc://", "ftp://mac", "x:0", "a:-1", "a:65536", "host:", ":49580",
      "one.two#mac", "host?something", "a b", "vnc://a:b@host", "1.2.3.999",
      "abc..def", "-host", "host/path", "[abc]", "[::1]abc", "a\u{0}b", "a;ls",
    ] {
      do {
        _ = try Address(input)
        fatalError(input)
      } catch {}
    }
  }

  func testRecency() throws {
    var history: [Recent] = []
    for n in 1...11 {
      history = Recent.adding(try Address("mac-\(n).local"), name: "电脑 \(n)", to: history)
    }
    history = Recent.adding(try Address("MAC-3.local:49580"), name: nil, to: history)
    equal(history.count, 10)
    equal(history.first?.name, "电脑 3")
    equal(history.last?.id, "mac-2.local")
    equal(Set(history.map(\.id)).count, 10)
  }

  @MainActor final class Pair {
    var server: Channel?
    var client: Channel?
    var done: CheckedContinuation<Void, Never>?
    func finish() {
      guard let done else { return }
      self.done = nil
      server?.close()
      client?.close()
      done.resume()
    }
  }

  static func testLink(wrong: Bool) async {
    let key = "0042"
    let settings = Invitation.parameters()
    settings.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try! NWListener(using: settings)
    let pair = Pair()
    defer { listener.cancel() }
    let pattern = Data((0..<700000).map { UInt8($0 % 241) })
    await withCheckedContinuation { continuation in
      pair.done = continuation
      listener.newConnectionHandler = { raw in
        MainActor.assumeIsolated {
          let server = Channel(raw, code: key)
          pair.server = server
          server.ready = { precondition(!wrong) }
          server.ended = { error in
            if wrong && pair.done != nil { equal(error, .code) }
          }
          server.received = { kind, data in
            precondition(!wrong && kind == .request)
            server.send(.video, pattern)
            server.send(.ack)
          }
          server.start()
        }
      }
      listener.stateUpdateHandler = { state in
        MainActor.assumeIsolated {
          if case .failed(let err) = state { fatalError(err.localizedDescription) }
          guard case .ready = state, let port = listener.port else { return }
          let client = Channel(
            try! Invitation("127.0.0.1:\(port.rawValue)", code: wrong ? "0043" : key)
          )
          pair.client = client
          client.ready = {
            precondition(!wrong)
            client.send(.request)
          }
          var gotVideo = false
          client.received = { type, data in
            if type == .video {
              equal(data, pattern)
              gotVideo = true
            }
            if type == .ack {
              precondition(gotVideo)
              pair.finish()
            }
          }
          client.ended = { error in
            if pair.done != nil {
              precondition(wrong && error == .code, error.localizedDescription)
              pair.finish()
            }
          }
          client.start()
        }
      }
      listener.start(queue: .main)
    }
  }
}
