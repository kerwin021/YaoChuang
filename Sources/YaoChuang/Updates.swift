import Combine
import ConnectionKit
import Sparkle
import SwiftUI

@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
  let connections = Connections()
  private let gate = UpdateGate()
  private var subscriptions = Set<AnyCancellable>()
  private var controller: SPUStandardUpdaterController?
  @Published private(set) var canCheck = false
  @Published private(set) var automatic = false
  @Published private(set) var downloads = false
  @Published private(set) var postponed = false

  func start() {
    guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else {
      return
    }
    let controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    self.controller = controller
    let updater = controller.updater
    controller.startUpdater()
    updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
    updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$downloads)

    // Read the final state, not the transient gap between connecting and viewing.
    connections.objectWillChange
      .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
      .sink { [weak self] in
        guard let self, self.postponed, !self.connections.blocksUpdates else { return }
        self.postponed = false
        self.gate.resumeIfIdle(blocked: self.connections.blocksUpdates)
      }
      .store(in: &subscriptions)
  }

  func check() {
    guard canCheck, !connections.blocksUpdates else { return }
    controller?.checkForUpdates(nil)
  }

  func setAutomatic(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
  func setDownloads(_ enabled: Bool) { controller?.updater.automaticallyDownloadsUpdates = enabled }

  private func requireIdle() throws {
    if connections.blocksUpdates {
      throw NSError(domain: "app.yaochuang.desktop.updates", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "请在结束远程连接或共享后检查更新。"
      ])
    }
  }

  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    try requireIdle()
  }

  func updater(
    _ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck
  ) throws {
    try requireIdle()
  }

  func updater(
    _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    postponed = gate.postpone(ifBlocked: connections.blocksUpdates, install: installHandler)
    return postponed
  }

  func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
    connections.restarting = true
  }

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
    connections.restarting = false
  }
}

struct UpdateMenu: View {
  @ObservedObject var updates: Updates
  @ObservedObject var model: Connections

  var body: some View {
    Button(updates.postponed ? "会话结束后安装更新" : "检查更新…") { updates.check() }
      .disabled(!updates.canCheck || model.blocksUpdates || updates.postponed)
    Toggle("自动检查更新", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic))
    Toggle("自动下载并在退出时安装", isOn: Binding(get: { updates.downloads }, set: updates.setDownloads))
      .disabled(!updates.automatic)
    Link("版本记录", destination: URL(string: "https://github.com/kerwin021/YaoChuang/releases")!)
  }
}
