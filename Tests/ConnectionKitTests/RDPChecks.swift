import ConnectionKit
import Foundation

@MainActor enum RDPChecks {
  static func validate() throws {
    for (raw, expected) in [
      ("PC.local:3389", "rdp://pc.local"),
      ("RDP://192.168.0.1:3390", "rdp://192.168.0.1:3390"),
      ("[fd00::1]:3389", "rdp://[fd00::1]"),
      ("rdp://[::1]:49580", "rdp://[::1]:49580"),
    ] {
      equal(try RDPAddress(raw).id, expected)
      equal(try RDPAddress(expected).id, expected)
    }
    for invalid in [
      "rdp://", "rdp://x:0", "rdp://user@server", "rdp://server:65536", "vnc://desk",
      "rdp://server/path",
    ] {
      precondition((try? RDPAddress(invalid)) == nil)
    }
    let account = try RDPLogin(username: "OFFICE\\demo", password: "temp")
    equal(account.user, "demo")
    equal(account.domain, "OFFICE")
    equal(try RDPLogin(username: "abc@example.test", password: "temp").domain, "")
    for bad in ["", "\\user", "a\\b\\c", "a\\", "us\0er"] {
      precondition((try? RDPLogin(username: bad, password: "temp")) == nil)
    }
    precondition((try? RDPLogin(username: "demo", password: "")) == nil)
    print("PASS: RDP IPv4/IPv6, custom ports, account/domain, credentials excluded from addresses")
  }

  // Runs only against the bundled synthetic FreeRDP peer on loopback.
  static func run() async throws {
    let mode = CommandLine.arguments.last!
    let scroll = mode == "scroll"
    var start = ContinuousClock.now
    var frames = 0
    let session = RDPSession()
    let helper = URL(fileURLWithPath: ".rdp/YCRemote")
    let target = try RDPAddress("127.0.0.1:49583")
    let creds = try RDPLogin(username: "test1", password: mode == "bad" ? "invalid" : "xxxxxx")
    var prompt = false
    var login = false
    var received = false
    var done = false
    session.challenge = { cert in
      precondition(!prompt && !cert.trusted && cert.host == "127.0.0.1")
      equal(cert.fingerprint, ProcessInfo.processInfo.environment["TEST_FINGERPRINT"] ?? "")
      prompt = true
      session.respond(allow: mode != "reject")
    }
    session.authenticated = {
      precondition(prompt && (mode == "success" || scroll || mode == "compat"))
      login = true
      start = .now
    }
    session.ended = { error in
      switch (mode, error) {
      case ("reject", .certificate), ("bad", .remote(1)): precondition(prompt && !login)
      default: fatalError(error.localizedDescription)
      }
      done = true
    }
    session.frame = { image in
      precondition(login && prompt)
      if scroll {
        frames += 1
        equal(image.width, 2560)
        equal(image.height, 1440)
        guard let crop = image.cropping(to: CGRect(x: 1535, y: 895, width: 1, height: 1)),
          let data = crop.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
        else { fatalError() }
        if bytes[0] == 60 {
          precondition(frames >= 4)
          print("60 tiled updates in \(start.duration(to:.now)), \(frames) display callbacks")
          received = true
          done = true
        }
        return
      }
      equal(image.width, 3840)
      equal(image.height, 2160)
      guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
        fatalError()
      }
      if bytes[(32 * 3840 + 64) * 4] != 200 { return }
      equal(bytes[0], 200)
      equal(bytes[1], 100)
      equal(bytes[2], 20)
      session.send(ControlEvent(.move, x: 0.5, y: 0.5))
      session.send(ControlEvent(.down, x: 0.5, y: 0.5))
      session.send(ControlEvent(.up, x: 0.5, y: 0.5))
      session.send(ControlEvent(.keyDown, code: 0))
      session.send(ControlEvent(.release))
      session.secureAttention()
      received = true
      done = true
    }
    try session.start(
      target, login: creds, resolution: scroll ? .qhd : .uhd, accelerated: mode != "compat",
      executable: helper)
    for _ in 0..<1500 {
      if done { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(done && (received == (mode == "success" || scroll || mode == "compat")))
    try await Task.sleep(for: .milliseconds(120))
    session.close()
    try await Task.sleep(for: .milliseconds(250))
    print("PASS: RDP loopback " + mode)
  }
}
