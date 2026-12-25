import CoreGraphics
import Foundation
import zlib

struct VNCRect {
  let x, y, w, h: Int
  init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
    self.x = x
    self.y = y
    self.w = w
    self.h = h
  }
}

final class VNCFramebuffer {
  private(set) var width = 0
  private(set) var height = 0
  private var pixels = Data()
  private var decoder: VNCInflater?
  func resize(_ w: Int, _ h: Int) throws {
    guard w > 0, h > 0, w <= 16384, h <= 16384, w * h <= 32 * 1024 * 1024 else {
      throw VNCError.tooLarge
    }
    width = w
    height = h
    pixels = Data(count: w * h * 4)
  }
  func valid(_ rect: VNCRect) -> Bool {
    rect.w > 0 && rect.h > 0 && rect.x >= 0 && rect.y >= 0 && rect.w <= width - rect.x
      && rect.h <= height - rect.y
  }
  func draw(_ data: Data, in rect: VNCRect) throws {
    guard valid(rect), data.count == rect.w * rect.h * 4 else { throw VNCError.invalid }
    if rect.w == width && rect.h == height {
      pixels = data
      return
    }
    data.withUnsafeBytes { src in
      pixels.withUnsafeMutableBytes { target in
        for y in 0..<rect.h {
          memcpy(
            target.baseAddress! + ((rect.y + y) * width + rect.x) * 4,
            src.baseAddress! + rect.w * y * 4, rect.w * 4)
        }
      }
    }
  }
  func copy(_ rect: VNCRect, from x: Int, _ y: Int) throws {
    guard valid(rect), valid(VNCRect(x, y, rect.w, rect.h)) else { throw VNCError.invalid }
    pixels.withUnsafeMutableBytes { dest in
      for index in 0..<rect.h {
        let row = rect.y > y ? rect.h - index - 1 : index
        memmove(
          dest.baseAddress! + ((rect.y + row) * width + rect.x) * 4,
          dest.baseAddress! + ((y + row) * width + x) * 4, rect.w * 4)
      }
    }
  }
  func fill(_ rect: VNCRect, _ color: UInt32) throws {
    guard valid(rect) else { throw VNCError.invalid }
    pixels.withUnsafeMutableBytes { dest in
      let ptr = dest.bindMemory(to: UInt32.self)
      for row in rect.y..<(rect.y + rect.h) {
        ptr.baseAddress!.advanced(by: width * row + rect.x).update(repeating: color, count: rect.w)
      }
    }
  }
  func inflate(_ bytes: Data, in rect: VNCRect) throws {
    if decoder == nil { decoder = try VNCInflater() }
    let output = try decoder!.decode(bytes, expected: rect.w * rect.h * 4)
    try draw(output, in: rect)
  }
  func image() throws -> CGImage {
    let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    guard let provider = CGDataProvider(data: pixels as CFData),
      let image = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: layout),
        provider: provider,
        decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw VNCError.invalid }
    return image
  }
}

private final class VNCInflater {
  private let stream: UnsafeMutablePointer<z_stream>
  init() throws {
    let pointer = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    pointer.initialize(to: z_stream())
    guard inflateInit_(pointer, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      pointer.deinitialize(count: 1)
      pointer.deallocate()
      throw VNCError.invalid
    }
    stream = pointer
  }
  deinit {
    inflateEnd(stream)
    stream.deinitialize(count: 1)
    stream.deallocate()
  }
  func decode(_ bytes: Data, expected: Int) throws -> Data {
    var out = Data(count: expected + 1)
    try bytes.withUnsafeBytes { source in
      try out.withUnsafeMutableBytes { target in
        stream.pointee.next_in = UnsafeMutablePointer(
          mutating: source.bindMemory(to: Bytef.self).baseAddress!)
        stream.pointee.avail_in = uInt(bytes.count)
        stream.pointee.next_out = target.bindMemory(to: Bytef.self).baseAddress!
        stream.pointee.avail_out = uInt(expected + 1)
        defer {
          stream.pointee.next_in = nil
          stream.pointee.next_out = nil
        }
        let status = inflate(stream, Z_SYNC_FLUSH)
        guard status == Z_OK || status == Z_STREAM_END, stream.pointee.avail_in == 0,
          stream.pointee.avail_out == 1
        else { throw VNCError.invalid }
        if status == Z_STREAM_END { inflateReset(stream) }
      }
    }
    out.removeLast()
    return out
  }
}

extension RFBReader {
  func hextile(_ rect: VNCRect) async throws {
    var background: UInt32?
    var foreground: UInt32?
    for y in stride(from: rect.y, to: rect.y + rect.h, by: 16) {
      for x in stride(from: rect.x, to: rect.x + rect.w, by: 16) {
        let tile = VNCRect(x, y, min(16, rect.x + rect.w - x), min(16, rect.y + rect.h - y))
        let flags = try await read(1)[0]
        if flags & 1 != 0 {
          try display.draw(try await read(tile.w * tile.h * 4), in: tile)
          background = nil
          foreground = nil
          continue
        }
        if flags & 2 != 0 { background = try await read(4).number(0, UInt32.self).bigEndian }
        if flags & 4 != 0 { foreground = try await read(4).number(0, UInt32.self).bigEndian }
        guard let background else { throw VNCError.invalid }
        try display.fill(tile, background)
        if flags & 8 == 0 { continue }
        let count = Int(try await read(1)[0])
        let coloured = flags & 16 != 0
        let size = coloured ? 6 : 2
        let parts = try await read(count * size)
        for i in 0..<count {
          let n = (i + 1) * size - 2
          let colour = coloured ? parts.number(n - 4, UInt32.self).bigEndian : foreground
          let a = Int(parts[n])
          let b = Int(parts[n + 1])
          let dx = a >> 4
          let dy = a & 15
          let w = (b >> 4) + 1
          let h = (b & 15) + 1
          guard let colour, dx + w <= tile.w, dy + h <= tile.h else { throw VNCError.invalid }
          try display.fill(VNCRect(x + dx, y + dy, w, h), colour)
        }
        if coloured { foreground = nil }
      }
    }
  }
}
