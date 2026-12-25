import CoreGraphics
import Foundation

// Mac physical keys -> IBM PC set 1. Bit 8 marks an extended scan code.
struct RDPInput {
  private static let keys: [UInt16: UInt16] = [
    0: 30, 1: 31, 2: 32, 3: 33, 4: 35, 5: 34, 6: 44, 7: 45, 8: 46, 9: 47, 10: 86, 11: 48, 12: 16,
    13: 17,
    14: 18, 15: 19, 16: 21, 17: 20, 18: 2, 19: 3, 20: 4, 21: 5, 22: 7, 23: 6, 24: 13, 25: 10, 26: 8,
    27: 12, 28: 9, 29: 11, 30: 27, 31: 24, 32: 22, 33: 26, 34: 23, 35: 25, 36: 28, 37: 38, 38: 36,
    39: 40,
    40: 37, 41: 39, 42: 43, 43: 51, 44: 53, 45: 49, 46: 50, 47: 52, 48: 15, 49: 57, 50: 41, 51: 14,
    53: 1,
    65: 83, 67: 55, 69: 78, 71: 69, 75: 0x135, 76: 0x11c, 78: 74, 82: 82, 83: 79, 84: 80, 85: 81,
    86: 75,
    87: 76, 88: 77, 89: 71, 91: 72, 92: 73, 96: 63, 97: 64, 98: 65, 99: 61, 100: 66, 101: 67,
    103: 87, 109: 68,
    111: 88, 114: 0x152, 115: 0x147, 116: 0x149, 117: 0x153, 118: 62, 119: 0x14f, 120: 60,
    121: 0x151,
    122: 59, 123: 0x14b, 124: 0x14d, 125: 0x150, 126: 0x148,
  ]
  private var held = Set<UInt16>()
  private var buttons = Set<UInt16>()
  private var x: UInt16 = 0, y: UInt16 = 0
  private var wheelX = 0, wheelY = 0
  private static func packet(_ kind: UInt16, _ flag: UInt16, _ value: UInt16, _ last: UInt16 = 0)
    -> Data
  {
    var result = Data()
    for word in [kind, flag, value, last] { result.appendNumber(word) }
    return result
  }
  static let secureAttention = [(29, 1), (56, 1), (0x153, 1), (0x153, 0), (56, 0), (29, 0)].reduce(
    into: Data()
  ) {
    $0.append(packet(2, UInt16($1.1), UInt16($1.0)))
  }
  mutating func message(_ event: ControlEvent, size: CGSize) -> Data {
    var result = Data()
    func key(_ code: UInt16, _ down: Bool) {
      let repeatKey = held.contains(code)
      if down { held.insert(code) } else if held.remove(code) == nil { return }
      result.append(Self.packet(2, down ? (repeatKey ? 2 : 1) : 0, code))
    }
    if event.kind == .release {
      for code in held.sorted() { key(code, false) }
      for button in buttons { result.append(Self.packet(1, button, x, y)) }
      buttons.removeAll()
      wheelX = 0
      wheelY = 0
      return result
    }
    let flags = CGEventFlags(rawValue: event.flags)
    let mods: [(UInt16, Bool)] = [
      (42, flags.contains(.maskShift)),
      (29, flags.contains(.maskControl) || flags.contains(.maskCommand)),
      (56, flags.contains(.maskAlternate)),
    ]
    for (code, down) in mods where held.contains(code) != down { key(code, down) }
    switch event.kind {
    case .keyDown, .keyUp:
      if let code = Self.keys[event.code] { key(code, event.kind == .keyDown) }
    case .move, .down, .up, .scroll:
      let point = event.position(in: CGRect(origin: .zero, size: size))
      x = UInt16(point.x)
      y = UInt16(point.y)
      switch event.kind {
      case .move: result.append(Self.packet(1, 0x800, x, y))
      case .down, .up:
        guard event.code < 3 else { break }
        let button: UInt16 = 0x1000 << event.code
        let down = event.kind == .down
        if down { buttons.insert(button) } else { buttons.remove(button) }
        result.append(Self.packet(1, button | (down ? 0x8000 : 0), x, y))
      case .scroll:
        func wheel(_ flag: UInt16, _ value: inout Int) {
          let ticks = max(-8, min(8, value / 12))
          value %= 12
          for _ in 0..<abs(ticks) {
            result.append(Self.packet(1, flag | (ticks > 0 ? 120 : 392), x, y))
          }
        }
        wheelY += event.dy
        wheelX -= event.dx
        wheel(0x200, &wheelY)
        wheel(0x400, &wheelX)
      default: break
      }
    case .release: break
    }
    return result
  }
}
