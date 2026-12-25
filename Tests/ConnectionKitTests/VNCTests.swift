import ConnectionKit
import CoreVideo
import Foundation
import Network
import zlib

extension Data {
  fileprivate mutating func put<T: FixedWidthInteger>(_ value: T) {
    var order = value.bigEndian
    Swift.withUnsafeBytes(of: &order) { append(contentsOf: $0) }
  }
  fileprivate mutating func rectangle(
    _ x: UInt16, _ y: UInt16, _ w: UInt16, _ h: UInt16, _ encoding: Int32
  ) {
    put(x)
    put(y)
    put(w)
    put(h)
    put(encoding)
  }
}

// Disposable RFB peer. Binds exclusively to the loopback interface and paints synthetic pixels.
// The public fixture string "yc-demo" never grants access to a real account or screen.
@MainActor final class VNCTests {
  private enum Scenario: CaseIterable { case standard, legacy, wrong, missing, oversized, badRect }
  private var listener: NWListener?
  private var client: VNCSession?
  private var peer: NWConnection?
  private var result: CheckedContinuation<Void, Never>?
  private var mode = Scenario.standard
  private var preview = false
  private var display = Data()

  func run(preview: Bool = false) async throws {
    self.preview = preview
    if preview {
      let buffer = DisplayTests.pattern(width: 3840, height: 2160)
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let pixels = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
      let count = CVPixelBufferGetBytesPerRow(buffer) * 2160
      precondition(count == 3840 * 2160 * 4)
      var length = compressBound(uLong(count))
      var bytes = Data(count: Int(length))
      let status = bytes.withUnsafeMutableBytes { ptr in
        compress2(ptr.bindMemory(to: UInt8.self).baseAddress, &length, pixels, uLong(count), 1)
      }
      precondition(status == Z_OK)
      display = Data([0, 0, 0, 1])
      display.rectangle(0, 0, 3840, 2160, 6)
      display.put(UInt32(length))
      display.append(bytes.prefix(Int(length)))
      try await runOne(.standard)
    } else {
      equal(try VNCAddress(" VNC://Studio.local.:5900/ ").id, "vnc://studio.local")
      equal(try VNCAddress("[fd00::1]:49580").id, "vnc://[fd00::1]:49580")
      equal(try VNCAddress("mac").endpoint.port, 5900)
      precondition((try? VNCAddress("vnc://login:pwd@host")) == nil)
      let target = try VNCAddress("127.0.0.1")
      for wrong in ["", "123456789", "中"] {
        precondition((try? VNCSession(target, password: wrong)) == nil)
      }
      for item in Scenario.allCases { try await runOne(item) }
      print(
        "PASS: Apple banner, VNC 3.3/3.8, password validation, denied auth, missing VNC option, pixel formats, copy, resize, input and frame limits"
      )
    }
  }

  private func runOne(_ scenario: Scenario) async throws {
    mode = scenario
    let options = NWParameters.tcp
    options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: preview ? 49582 : .any)
    let server = try NWListener(using: options)
    listener = server
    server.newConnectionHandler = { [weak self] incoming in
      MainActor.assumeIsolated {
        guard let self, self.peer == nil else {
          incoming.cancel()
          return
        }
        self.peer = incoming
        incoming.start(queue: .main)
        Task {
          do { try await self.serve(incoming) } catch {
            if !self.preview && self.peer === incoming && self.result != nil {
              fatalError("Fixture disconnected early: \(error)")
            }
          }
          if self.peer === incoming { self.peer = nil }
          incoming.cancel()
        }
      }
    }
    server.stateUpdateHandler = { [weak self] state in
      MainActor.assumeIsolated {
        if case .failed(let error) = state { fatalError(error.localizedDescription) }
        guard let self, case .ready = state, let port = server.port else { return }
        if self.preview {
          print("Preview available at 127.0.0.1:\(port.rawValue)")
          fflush(stdout)
        } else {
          self.connect(port.rawValue)
        }
      }
    }
    let deadline = Task { [weak self] in
      guard let self else { return }
      try? await Task.sleep(for: .seconds(self.preview ? 240 : 8))
      if !Task.isCancelled {
        if !self.preview { fatalError("Timed out checking \(scenario)") }
        self.finish()
      }
    }
    await withCheckedContinuation { done in
      self.result = done
      server.start(queue: .main)
    }
    deadline.cancel()
    server.stateUpdateHandler = nil
    server.cancel()
    listener = nil
  }

  private func finish() {
    let done = result
    result = nil
    client?.close()
    client = nil
    peer?.cancel()
    peer = nil
    done?.resume()
  }

  private func connect(_ port: UInt16) {
    let session = try! VNCSession(VNCAddress("127.0.0.1:\(port)"), password: "yc-demo")
    client = session
    session.ended = { [weak self] error in
      guard let self else { return }
      switch self.mode {
      case .wrong: equal(error, .authentication)
      case .missing: equal(error, .noPasswordMode)
      case .oversized: equal(error, .tooLarge)
      case .badRect: equal(error, .invalid)
      default: fatalError("Unexpected \(error)")
      }
      self.finish()
    }
    session.frame = { [weak self] image in
      guard let self else { return }
      equal(image.width, 32)
      equal(image.height, 16)
      let bytes = image.dataProvider!.data! as Data
      equal(Array(bytes[0..<4]), [4, 5, 6, 0])
      equal(Array(bytes[4..<8]), [1, 2, 3, 0])
      equal(Array(bytes[64..<68]), [4, 5, 6, 0])
      equal(Array(bytes[128..<132]), [11, 22, 33, 0])
      equal(Array(bytes[256..<260]), [42, 43, 44, 0])
      self.client?.send(ControlEvent(.down, x: 0.5, y: 0.25))
      self.client?.send(ControlEvent(.keyDown, code: 0))
      self.client?.send(ControlEvent(.release))
    }
    session.start()
  }

  private func serve(_ c: NWConnection) async throws {
    let scenario = mode
    func send(_ data: Data) { c.send(content: data, completion: .idempotent) }
    func take(_ n: Int) async throws -> Data {
      try await withCheckedThrowingContinuation { continuation in
        c.receive(minimumIncompleteLength: n, maximumLength: n) { bytes, _, _, _ in
          if let bytes, bytes.count == n {
            continuation.resume(returning: bytes)
          } else {
            continuation.resume(throwing: VNCError.disconnect)
          }
        }
      }
    }
    func require(_ data: Data) async throws {
      guard try await take(data.count) == data else { throw VNCError.invalid }
    }
    let legacy = scenario == .legacy
    send(Data("RFB 003.".utf8))
    send(Data((legacy ? "003\n" : "889\n").utf8))
    try await require(Data((legacy ? "RFB 003.003\n" : "RFB 003.008\n").utf8))
    if scenario == .missing {
      send(Data([1, 30]))
      _ = try? await take(1)
      return
    }
    if legacy {
      send(Data([0, 0, 0, 2]))
    } else {
      send(Data([2, 30, 2]))
      try await require(Data([2]))
    }
    send(Data(0..<16))
    let response = try await take(16)
    let expected = Data([
      0x99, 0x03, 0x1f, 0xc9, 0x31, 0x21, 0x81, 0x4d, 0x80, 0x20, 0xda, 0x6e, 0x73, 0x0c, 0x88,
      0x8d,
    ])
    if scenario == .wrong || response != expected {
      send(Data([0, 0, 0, 1]))
      _ = try? await take(1)
      return
    }
    send(Data([0, 0, 0, 0]))
    try await require(Data([1]))
    var info = Data()
    info.put(UInt16(preview ? 3840 : scenario == .oversized ? 60000 : 16))
    info.put(UInt16(preview ? 2160 : 16))
    info.append(contentsOf: [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
    info.put(UInt32(4))
    info.append(Data("Test".utf8))
    send(info)
    if scenario == .oversized {
      _ = try? await take(1)
      return
    }
    let format = try await take(20)
    guard format[0] == 0, format[4] == 32 else { throw VNCError.invalid }
    let options = try await take(4)
    _ = try await take(Int(options[3]) * 4)
    _ = try await take(10)
    if preview {
      send(display)
      print("4K frame sent")
      fflush(stdout)
      while true {
        switch try await take(1)[0] {
        case 3: _ = try await take(9)
        case 4:
          _ = try await take(7)
          print("Keyboard")
          fflush(stdout)
        case 5:
          if try await take(5)[0] != 0 {
            print("Pointer")
            fflush(stdout)
          }
        default: return
        }
      }
    }
    var update = Data([0, 0, 0, 1])
    if scenario == .badRect {
      update.rectangle(15, 15, 4, 4, 0)
      send(update)
      _ = try? await take(1)
      return
    }
    update.rectangle(0, 0, 32, 16, -223)
    send(update)
    try await require(Data([3, 0, 0, 0, 0, 0, 0, 32, 0, 16]))
    var rectangles = Data([0, 0, 0, 4])
    rectangles.rectangle(0, 0, 16, 16, 5)
    rectangles.append(contentsOf: [14, 1, 2, 3, 0, 4, 5, 6, 0, 1, 0, 0])
    rectangles.rectangle(16, 0, 16, 16, 1)
    rectangles.append(contentsOf: [0, 0, 0, 0])
    rectangles.rectangle(0, 1, 1, 1, 0)
    rectangles.append(contentsOf: [11, 22, 33, 0])
    rectangles.rectangle(0, 2, 1, 1, 6)
    let compressed: [UInt8] = [120, 156, 211, 210, 214, 97, 0, 0, 1, 133, 0, 130]
    rectangles.put(UInt32(compressed.count))
    rectangles.append(contentsOf: compressed)
    send(rectangles)
    try await require(Data([3, 1, 0, 0, 0, 0, 0, 32, 0, 16]))
    try await require(
      Data([5, 1, 0, 16, 0, 4, 4, 1, 0, 0, 0, 0, 0, 97, 4, 0, 0, 0, 0, 0, 0, 97, 5, 0, 0, 16, 0, 4])
    )
    finish()
  }
}
