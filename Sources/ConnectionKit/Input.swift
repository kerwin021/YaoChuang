import CoreGraphics
import Foundation

public struct ControlEvent: Codable {
  public enum Kind: String, Codable { case move, down, up, scroll, keyDown, keyUp, release }
  public var kind: Kind
  public var x, y: Double
  public var flags: UInt64
  public var code: UInt16
  public var count: Int
  public var dx, dy: Int
  public init(
    _ kind: Kind, x: Double = 0, y: Double = 0, flags: UInt64 = 0, code: UInt16 = 0, count: Int = 1,
    dx: Int = 0, dy: Int = 0
  ) {
    self.kind = kind
    self.x = x
    self.y = y
    self.flags = flags
    self.code = code
    self.count = count
    self.dx = dx
    self.dy = dy
  }
  public func position(in bounds: CGRect) -> CGPoint {
    CGPoint(
      x: bounds.minX + min(bounds.width - 1, max(0, x * bounds.width)),
      y: bounds.minY + min(bounds.height - 1, max(0, y * bounds.height)))
  }
  public static func normalized(_ p: CGPoint, rect: CGRect) -> CGPoint? {
    guard rect.width > 0, rect.height > 0, rect.contains(p) else { return nil }
    return CGPoint(x: (p.x - rect.minX) / rect.width, y: (p.y - rect.minY) / rect.height)
  }
}
