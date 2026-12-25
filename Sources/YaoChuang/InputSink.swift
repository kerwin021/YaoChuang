import AppKit
import ConnectionKit

// Called only in a locally approved, active control session.
@MainActor final class InputSink {
  private var keys = Set<UInt16>()
  private var pressed: CGMouseButton?
  private var lastPoint = CGPoint.zero
  private let mask: CGEventFlags = [
    .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift, .maskSecondaryFn,
  ]
  func apply(_ event: ControlEvent, bounds: CGRect) {
    guard bounds.width > 0, bounds.height > 0, event.x.isFinite, event.y.isFinite else { return }
    let flags = CGEventFlags(rawValue: event.flags).intersection(mask)
    let location = event.position(in: bounds)
    var input: CGEvent?
    switch event.kind {
    case .release:
      release()
      return
    case .keyDown, .keyUp:
      guard event.code < 128 else { return }
      let down = event.kind == .keyDown
      let repeated = keys.contains(event.code)
      if down { keys.insert(event.code) } else if keys.remove(event.code) == nil { return }
      input = CGEvent(keyboardEventSource: nil, virtualKey: event.code, keyDown: down)
      if down && repeated { input?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    case .scroll:
      input = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
        wheel1: Int32(max(-2000, min(2000, event.dy))),
        wheel2: Int32(max(-2000, min(2000, event.dx))), wheel3: 0)
      input?.location = location
    case .move, .up, .down:
      let type: CGEventType
      let button =
        pressed ?? (event.code == 1 ? CGMouseButton.right : (event.code == 2 ? .center : .left))
      if event.kind == .down {
        guard pressed == nil else { return }
        pressed = button
        type =
          button == .left ? .leftMouseDown : (button == .right ? .rightMouseDown : .otherMouseDown)
      } else if event.kind == .up {
        guard pressed != nil else { return }
        pressed = nil
        type = button == .left ? .leftMouseUp : (button == .right ? .rightMouseUp : .otherMouseUp)
      } else if pressed != nil {
        type =
          button == .left
          ? .leftMouseDragged : (button == .right ? .rightMouseDragged : .otherMouseDragged)
      } else {
        type = .mouseMoved
      }
      lastPoint = location
      input = CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: button)
      if event.kind != .move {
        input?.setIntegerValueField(
          .mouseEventClickState, value: Int64(max(1, min(3, event.count))))
      }
    }
    input?.flags = flags
    input?.post(tap: .cghidEventTap)
  }
  func release() {
    for key in keys {
      CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)?.post(tap: .cghidEventTap)
    }
    keys.removeAll()
    if let button = pressed {
      let type: CGEventType =
        button == .left ? .leftMouseUp : (button == .right ? .rightMouseUp : .otherMouseUp)
      CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: lastPoint, mouseButton: button)?
        .post(tap: .cghidEventTap)
      pressed = nil
    }
  }
}
