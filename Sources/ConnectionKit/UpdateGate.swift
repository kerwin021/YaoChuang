// The updater can finish downloading after a new session has started.
@MainActor
public final class UpdateGate {
  private var install: (() -> Void)?
  public init() {}

  public static func blocked(connecting: Bool, viewing: Bool, login: Bool, sharing: Bool) -> Bool {
    connecting || viewing || login || sharing
  }

  public func postpone(ifBlocked blocked: Bool, install: @escaping () -> Void) -> Bool {
    guard blocked else { return false }
    self.install = install
    return true
  }

  public func resumeIfIdle(blocked: Bool) {
    guard !blocked, let action = install else { return }
    install = nil
    action()
  }
}
