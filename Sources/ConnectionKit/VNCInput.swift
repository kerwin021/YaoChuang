import CoreGraphics
import Foundation

/// Translate physical ANSI Mac keycodes, including navigation keys and mouse buttons, to RFB.
struct VNCInput {
  private static let keysyms: [UInt16: UInt32] = [
    36: 0xff0d, 48: 0xff09, 51: 0xff08, 53: 0xff1b, 76: 0xff8d, 114: 0xff63, 115: 0xff50,
    116: 0xff55, 117: 0xffff, 119: 0xff57, 121: 0xff56, 123: 0xff51, 124: 0xff53, 125: 0xff54,
    126: 0xff52,
    122: 0xffbe, 120: 0xffbf, 99: 0xffc0, 118: 0xffc1, 96: 0xffc2, 97: 0xffc3,
    98: 0xffc4, 100: 0xffc5, 101: 0xffc6, 109: 0xffc7, 103: 0xffc8, 111: 0xffc9,
    65: 46, 67: 42, 69: 43, 75: 47, 78: 45, 81: 61, 82: 48, 83: 49, 84: 50, 85: 51, 86: 52, 87: 53,
    88: 54, 89: 55, 91: 56, 92: 57,
  ]
  private static let letters = Array("asdfhgzxcv_bqweryt123465=97-80]ou[ip_lj'k;\\,/nm._ `".utf8)
  private static let mods: [(CGEventFlags, UInt32)] = [
    (.maskShift, 0xffe1), (.maskControl, 0xffe3), (.maskAlternate, 0xffe9), (.maskCommand, 0xffe7),
  ]
  private var switches = Set<UInt32>()
  private var held = Set<UInt32>()
  private var buttons: UInt8 = 0
  private var px: UInt16 = 0
  private var py: UInt16 = 0

  mutating func message(_ action: ControlEvent, size: CGSize) -> Data {
    var bytes = Data()
    func key(_ symbol: UInt32, _ down: Bool) {
      bytes.append(contentsOf: [4, down ? 1 : 0, 0, 0])
      bytes.appendNumber(symbol)
    }
    func pointer(_ mask: UInt8) {
      bytes.append(contentsOf: [5, mask])
      bytes.appendNumber(px)
      bytes.appendNumber(py)
    }
    if action.kind == .release {
      for symbol in held { key(symbol, false) }
      held.removeAll()
      if buttons != 0 {
        buttons = 0
        pointer(0)
      }
    }
    let flags = CGEventFlags(rawValue: action.flags)
    for (mask, symbol) in Self.mods {
      let down = flags.contains(mask) && action.kind != .release
      if down != switches.contains(symbol) {
        key(symbol, down)
        if down { switches.insert(symbol) } else { switches.remove(symbol) }
      }
    }
    switch action.kind {
    case .release: break
    case .keyDown, .keyUp:
      let index = Int(action.code)
      var symbol = Self.keysyms[action.code]
      if symbol == nil, index < Self.letters.count, Self.letters[index] != 95 {
        symbol = UInt32(Self.letters[index])
      }
      if let symbol {
        let down = action.kind == .keyDown
        if down { held.insert(symbol) } else { held.remove(symbol) }
        key(symbol, down)
      }
    case .down, .up, .move, .scroll:
      let point = action.position(in: CGRect(origin: .zero, size: size))
      px = UInt16(point.x)
      py = UInt16(point.y)
      let bit: UInt8 = action.code == 0 ? 1 : action.code == 1 ? 4 : 2
      if action.kind == .down { buttons |= bit }
      if action.kind == .up { buttons &= ~bit }
      if action.kind == .scroll {
        for (delta, positive, negative) in [(action.dy, 8, 16), (action.dx, 32, 64)]
        where delta != 0 {
          let scroll = UInt8(delta > 0 ? positive : negative)
          for _ in 0..<max(1, min(8, abs(delta) / 12)) {
            pointer(buttons | scroll)
            pointer(buttons)
          }
        }
      } else {
        pointer(buttons)
      }
    }
    return bytes
  }
}
