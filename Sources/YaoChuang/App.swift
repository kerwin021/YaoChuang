import AppKit
import SwiftUI

@main
struct YaoChuangApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  var body: some Scene {
    Window("遥窗", id: "home") {
      Home()
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .windowToolbarStyle(.unifiedCompact(showsTitle: false))
    .defaultPosition(.center)
    .commands {
      CommandGroup(replacing: .help) {
        Button("遥窗使用指南") { NotificationCenter.default.post(name: .guide, object: nil) }
          .keyboardShortcut("?", modifiers: .command)
      }
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.activate(ignoringOtherApps: true)
  }
}

extension Notification.Name {
  static let guide = Notification.Name("showGuide")
}
