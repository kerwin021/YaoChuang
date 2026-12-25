import AppKit
import ConnectionKit
import Foundation
import Network
import VideoToolbox

@MainActor
enum DisplayTests {
  static func pattern(width: Int, height: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    precondition(
      CVPixelBufferCreate(
        nil, width, height, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer) == 0)
    let frame = buffer!
    CVPixelBufferLockBaseAddress(frame, [])
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    let context = CGContext(
      data: CVPixelBufferGetBaseAddress(frame), width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(frame), space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
        | CGImageAlphaInfo.premultipliedFirst.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let w = CGFloat(width)
    let h = CGFloat(height)
    NSGradient(colors: [
      NSColor(srgbRed: 0.03, green: 0.10, blue: 0.30, alpha: 1),
      NSColor(srgbRed: 0.1, green: 0.38, blue: 0.84, alpha: 1),
    ])!.draw(in: CGRect(x: 0, y: 0, width: w, height: h), angle: 28)
    for i in 0..<9 {
      NSColor(calibratedHue: CGFloat(i) / 10, saturation: 0.6, brightness: 1, alpha: 1).setFill()
      CGRect(x: w * 0.1 + CGFloat(i) * w * 0.09, y: h * 0.28, width: w * 0.08, height: h * 0.08)
        .fill()
    }
    for i in 0..<90 {
      NSColor.white.setFill()
      CGRect(x: 0.1 * w + CGFloat(i) * 5, y: 0.2 * h, width: 2, height: h * 0.04).fill()
    }
    func label(_ text: String, _ y: CGFloat, _ scale: CGFloat) {
      (text as NSString).draw(
        at: CGPoint(x: w * 0.1, y: h * y),
        withAttributes: [
          .foregroundColor: NSColor.white,
          .font: NSFont.systemFont(ofSize: h * scale, weight: .medium),
        ])
    }
    label("遥窗  /  本机画质测试", 0.76, 0.036)
    label("\(width) × \(height)", 0.55, 0.11)
    label("测试图   ·   Aa 12345   ·   键鼠事件仅回传至测试程序", 0.46, 0.024)
    return frame
  }
  static func encoded(_ w: Int, _ h: Int) async throws -> Data {
    let encoder = try VideoEncoder(width: w, height: h, quality: .auto)
    let frame = pattern(width: w, height: h)
    let data: Data? = await withCheckedContinuation { done in
      encoder.encode(frame, time: CMTime(value: 1, timescale: 60), keyFrame: true) { data in
        done.resume(returning: data)
      }
    }
    withExtendedLifetime(encoder) {}
    guard let data else { throw LinkError.invalid }
    return data
  }

  static func check() async throws {
    let reader = VideoReader()
    for bad in [Data(), Data(repeating: 255, count: 200), Data(repeating: 0, count: 109)] {
      precondition((try? reader.unpack(bad)) == nil)
    }
    for (w, h) in [(1920, 1080), (3840, 2160)] {
      let data = try await encoded(w, h)
      let sample = try reader.unpack(data)
      let fmt = sample.formatDescription!
      let size = CMVideoFormatDescriptionGetDimensions(fmt)
      equal(Int(size.width), w)
      equal(Int(size.height), h)
      var decoder: VTDecompressionSession?
      let status = VTDecompressionSessionCreate(
        allocator: nil, formatDescription: fmt, decoderSpecification: nil,
        imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &decoder)
      equal(status, noErr)
      let result = VTDecompressionSessionDecodeFrame(
        decoder!, sampleBuffer: sample, flags: [], infoFlagsOut: nil
      ) { status, _, image, _, _ in
        equal(status, noErr)
        equal(CVPixelBufferGetWidth(image!), w)
        equal(CVPixelBufferGetHeight(image!), h)
      }
      equal(result, noErr)
      VTDecompressionSessionWaitForAsynchronousFrames(decoder!)
      VTDecompressionSessionInvalidate(decoder!)
      print("PASS: H.264 \(w)x\(h), \(data.count) bytes")
    }
    let point = ControlEvent.normalized(
      CGPoint(x: 175, y: 100), rect: CGRect(x: 50, y: 50, width: 500, height: 200))!
    equal(
      ControlEvent(.move, x: point.x, y: point.y).position(
        in: CGRect(x: 0, y: 0, width: 1920, height: 1080)), CGPoint(x: 480, y: 270))
    equal(
      ControlEvent.normalized(
        CGPoint(x: 0, y: 0), rect: CGRect(x: 50, y: 50, width: 500, height: 200)), nil)
    precondition(
      Quality.auto.rate(pixels: 8_294_400, latency: 200)
        < Quality.auto.rate(pixels: 8_294_400, latency: 20))
    equal(Quality.smooth.dimensions(3840, 2160).0, 1920)
  }
}
