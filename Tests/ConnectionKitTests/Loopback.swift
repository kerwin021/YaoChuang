import ConnectionKit
import Foundation
import Network

// Synthetic frames only. No capture, saved credentials or posting events to the OS.
@MainActor
final class Loopback {
  private var link: Channel?
  private var listener: NWListener?
  private var frames = [Data]()
  private var mode = 0
  private var sending = false
  private var recorded = Set<String>()
  private var task: Task<Void, Never>?
  func run() async throws {
    frames = [
      try await DisplayTests.encoded(3840, 2160), try await DisplayTests.encoded(1920, 1080),
    ]
    let params = Invitation.parameters()
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 49581)
    let server = try NWListener(using: params)
    listener = server
    server.newConnectionHandler = { [weak self] raw in
      MainActor.assumeIsolated { self?.serve(raw) }
    }
    server.stateUpdateHandler = { state in
      if case .failed(let error) = state { fatalError(error.localizedDescription) }
      if case .ready = state {
        print("Ready for local preview")
        fflush(stdout)
      }
    }
    server.start(queue: .main)
    try await Task.sleep(for: .seconds(240))
    server.cancel()
    link?.close()
  }
  private func serve(_ raw: NWConnection) {
    link?.close()
    let channel = Channel(raw, code: "0427")
    link = channel
    channel.ended = { [weak self] _ in
      self?.task?.cancel()
      self?.sending = false
      print("Closed")
      fflush(stdout)
    }
    channel.received = { [weak self, weak channel] kind, data in
      guard let self, let channel else { return }
      switch kind {
      case .request:
        self.mode = 0
        channel.send(.accepted, Data([1]))
        self.task = Task { [weak self, weak channel] in
          while !Task.isCancelled {
            guard let self, let channel else { return }
            if !self.sending {
              self.sending = true
              channel.send(.video, self.frames[self.mode])
            }
            try? await Task.sleep(for: .milliseconds(60))
          }
        }
      case .input:
        if let event = try? JSONDecoder().decode(ControlEvent.self, from: data),
          self.recorded.insert(event.kind.rawValue).inserted
        {
          print("Input type: " + event.kind.rawValue)
          fflush(stdout)
        }
      case .quality:
        self.mode = data.first == Quality.smooth.rawValue ? 1 : 0
        print("Mode", self.mode)
        fflush(stdout)
      case .ack: self.sending = false
      default: break
      }
    }
    channel.start()
  }
}
