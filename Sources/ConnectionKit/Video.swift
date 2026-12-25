import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum Quality: UInt8, CaseIterable, Identifiable {
  case auto, detail, smooth
  public var id: UInt8 { rawValue }
  public var label: String {
    switch self {
    case .auto: return "自动"
    case .detail: return "清晰优先"
    case .smooth: return "流畅优先"
    }
  }
  public var fps: Int { self == .smooth ? 30 : 60 }
  public func dimensions(_ w: Int, _ h: Int) -> (Int, Int) {
    let wide = self == .smooth ? 1920 : 3840
    let short = self == .smooth ? 1080 : 2160
    let scale = min(1, Double(wide) / Double(max(w, h)), Double(short) / Double(min(w, h)))
    return (max(2, Int(Double(w) * scale) / 2 * 2), max(2, Int(Double(h) * scale) / 2 * 2))
  }
  public func rate(pixels: Int, latency: Int) -> Int {
    let target = max(5_000_000, min(65_000_000, pixels * 8))
    switch self {
    case .detail: return min(80_000_000, target + target / 3)
    case .smooth: return min(10_000_000, target)
    case .auto:
      return latency > 160 ? max(4_000_000, target / 5) : (latency > 65 ? target / 2 : target)
    }
  }
}

// H.264 AVCC access unit, with the SPS and PPS repeated so rendering can restart after a flush.
public final class VideoEncoder {
  private let session: VTCompressionSession
  public let width: Int
  public let height: Int
  public init(width: Int, height: Int, quality: Quality) throws {
    self.width = width
    self.height = height
    var result: VTCompressionSession?
    let specification =
      [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(width), height: Int32(height),
      codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
      imageBufferAttributes: nil,
      compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &result
    )
    guard status == noErr, let result else { throw LinkError.invalid }
    session = result
    let properties: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
      kVTCompressionPropertyKey_ExpectedFrameRate: quality.fps,
      kVTCompressionPropertyKey_MaxKeyFrameInterval: quality.fps * 2,
      kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
      kVTCompressionPropertyKey_AverageBitRate: quality.rate(pixels: width * height, latency: 0),
    ]
    for (key, value) in properties {
      VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
    }
    VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
    guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
      throw LinkError.invalid
    }
  }

  public func changeRate(_ bitrate: Int) {
    VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
  }

  deinit { VTCompressionSessionInvalidate(session) }

  public func encode(
    _ image: CVPixelBuffer, time: CMTime, keyFrame: Bool, output: @escaping (Data?) -> Void
  ) {
    let options: CFDictionary? =
      keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: image, presentationTimeStamp: time,
      duration: .invalid, frameProperties: options, infoFlagsOut: nil
    ) { status, _, sample in
      guard status == noErr, let sample else {
        output(nil)
        return
      }
      output(Self.pack(sample))
    }
    if status != noErr { output(nil) }
  }

  private static func pack(_ sample: CMSampleBuffer) -> Data? {
    guard let format = sample.formatDescription, let block = sample.dataBuffer else { return nil }
    var data = Data()
    for index in 0...1 {
      var bytes: UnsafePointer<UInt8>?
      var count = 0
      var header: Int32 = 0
      guard
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          format, parameterSetIndex: index,
          parameterSetPointerOut: &bytes, parameterSetSizeOut: &count, parameterSetCountOut: nil,
          nalUnitHeaderLengthOut: &header) == noErr, let bytes, header == 4, count > 0,
        count <= 4096
      else { return nil }
      data.appendNumber(UInt16(count))
      data.append(bytes, count: count)
    }
    let length = CMBlockBufferGetDataLength(block)
    let start = data.count
    data.count += length
    let status = data.withUnsafeMutableBytes { raw in
      CMBlockBufferCopyDataBytes(
        block, atOffset: 0, dataLength: length, destination: raw.baseAddress!.advanced(by: start))
    }
    return status == noErr ? data : nil
  }
}

public final class VideoReader {
  private var cached = Data()
  private var description: CMVideoFormatDescription?
  private var sequence: Int64 = 0
  public init() {}

  public func unpack(_ data: Data) throws -> CMSampleBuffer {
    guard data.count > 8 else { throw LinkError.invalid }
    let sps = Int(data.number(0, UInt16.self))
    guard (1...4096).contains(sps), sps + 4 < data.count else { throw LinkError.invalid }
    let pps = Int(data.number(sps + 2, UInt16.self))
    let offset = sps + pps + 4
    guard (1...4096).contains(pps), offset + 4 < data.count else { throw LinkError.invalid }
    let config = Data(data.prefix(offset))
    if config != cached {
      var fmt: CMFormatDescription?
      let status = config.withUnsafeBytes { raw -> OSStatus in
        let base = raw.bindMemory(to: UInt8.self).baseAddress!
        let pointers = [base.advanced(by: 2), base.advanced(by: sps + 4)]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: 2,
          parameterSetPointers: pointers, parameterSetSizes: [sps, pps], nalUnitHeaderLength: 4,
          formatDescriptionOut: &fmt)
      }
      guard status == noErr, let fmt else { throw LinkError.invalid }
      let size = CMVideoFormatDescriptionGetDimensions(fmt)
      guard size.width > 0, size.height > 0, max(size.width, size.height) <= 3840,
        min(size.width, size.height) <= 2160
      else { throw LinkError.invalid }
      description = fmt
      cached = config
    }
    let length = data.count - offset
    var block: CMBlockBuffer?
    guard let description,
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: length,
        blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0,
        blockBufferOut: &block) == noErr,
      let block
    else { throw LinkError.invalid }
    let status = data.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(
        with: raw.baseAddress!.advanced(by: offset), blockBuffer: block, offsetIntoDestination: 0,
        dataLength: length)
    }
    sequence += 1
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: sequence, timescale: 60),
      decodeTimeStamp: .invalid)
    var size = length
    var sample: CMSampleBuffer?
    guard status == noErr,
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: block, formatDescription: description,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1,
        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
    else { throw LinkError.invalid }
    if let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
  }
}
