import AppKit
import ConnectionKit
import ScreenCaptureKit

// One stream, one encoder. Back-pressure happens before encoding, so reference frames are never skipped.
@MainActor
final class Capture: NSObject, @preconcurrency SCStreamOutput, SCStreamDelegate {
  private var stream: SCStream?
  private var encoder: VideoEncoder?
  private var pending: (CVPixelBuffer, CMTime)?
  private var outstanding = 0
  private var keyFrame = true
  private var source = (0, 0)
  private var target = (0, 0)
  private var quality = Quality.auto
  private var latency = 0
  private var lastRate = 0
  private var updating = false
  private var running = true
  private var failures = 0
  var output: (Data) -> Void = { _ in }
  var failed: (String) -> Void = { _ in }
  var bounds = CGRect.zero

  private func config(_ value: Quality) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    let size = value.dimensions(source.0, source.1)
    config.width = size.0
    config.height = size.1
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(value.fps))
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.queueDepth = 5
    config.showsCursor = true
    config.capturesAudio = false
    config.captureResolution = .best
    config.scalesToFit = true
    return config
  }

  func start() async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    guard running,
      let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
    else { throw LinkError.closed }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let factor = CGFloat(filter.pointPixelScale)
    bounds = CGDisplayBounds(display.displayID)
    source = (Int(filter.contentRect.width * factor), Int(filter.contentRect.height * factor))
    guard source.0 > 0, source.1 > 0 else { throw LinkError.invalid }
    let config = config(quality)
    target = (config.width, config.height)
    let capture = SCStream(filter: filter, configuration: config, delegate: self)
    stream = capture
    try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    try await capture.startCapture()
    if !running { try? await capture.stopCapture() }
  }

  func switchTo(_ profile: Quality) {
    quality = profile
    guard !updating, let stream else { return }
    updating = true
    Task { [weak self] in
      guard let self else { return }
      defer { self.updating = false }
      repeat {
        let requested = self.quality
        let config = self.config(requested)
        do { try await stream.updateConfiguration(config) } catch {
          if self.running { self.failed("切换画质失败，请重新连接。") }
          return
        }
        guard self.running else { return }
        self.target = (config.width, config.height)
        self.pending = nil
        self.keyFrame = true
        self.adjust(self.latency, force: true)
        if requested == self.quality { return }
      } while self.running
    }
  }

  func adjust(_ ms: Int, force: Bool = false) {
    latency = force || latency == 0 ? ms : (latency * 2 + ms) / 3
    guard let encoder else { return }
    let bitrate = quality.rate(pixels: encoder.width * encoder.height, latency: latency)
    if bitrate != lastRate {
      encoder.changeRate(bitrate)
      lastRate = bitrate
    }
  }
  func sync() { keyFrame = true }
  func acknowledge() {
    outstanding = max(0, outstanding - 1)
    pump()
  }
  nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor [weak self] in
      if let self, self.running { self.failed("系统已停止共享，请重新开启。") }
    }
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of outputType: SCStreamOutputType
  ) {
    guard running, outputType == .screen, sampleBuffer.isValid,
      let info =
        (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]])?.first,
      let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
      let image = sampleBuffer.imageBuffer,
      (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)) == target
    else { return }
    pending = (image, sampleBuffer.presentationTimeStamp)
    pump()
  }

  private func pump() {
    guard running, outstanding < 4, let (image, time) = pending else { return }
    pending = nil
    if encoder?.width != target.0 || encoder?.height != target.1 {
      do {
        encoder = try VideoEncoder(width: target.0, height: target.1, quality: quality)
        keyFrame = true
        lastRate = 0
        adjust(latency, force: true)
      } catch {
        failed("视频编码器不可用，请关闭其他录屏程序后重试。")
        return
      }
    }
    guard let encoder else { return }
    outstanding += 1
    let force = keyFrame
    keyFrame = false
    encoder.encode(image, time: time, keyFrame: force) { [weak self, weak encoder] bytes in
      DispatchQueue.main.async {
        guard let self, self.running else { return }
        if encoder !== self.encoder {
          self.acknowledge()
          return
        }
        if let bytes {
          self.failures = 0
          self.output(bytes)
        } else {
          self.keyFrame = true
          self.failures += 1
          if self.failures >= 3 { self.failed("编码失败，请重新共享。") } else { self.acknowledge() }
        }
      }
    }
  }
  func stop() {
    running = false
    if let stream { Task { try? await stream.stopCapture() } }
    stream = nil
    pending = nil
    encoder = nil
  }
}
