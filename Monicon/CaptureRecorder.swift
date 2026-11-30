import Foundation
import AVFoundation
import CoreGraphics

final class CaptureRecorder {
    private let queue = DispatchQueue(label: "monicon.recording")
    private let slots = DispatchSemaphore(value: 2)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var timeline: RecordingTimeline?
    private var dimensions = CGSize.zero
    private var acceptedFrames = 0
    private var failure: Error?

    func start(width: Int, height: Int, fps: Int32, hostTime: Double, directory: URL) throws {
        try queue.sync {
            guard writer == nil else { throw Self.error("上一段录像尚未结束") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("Monicon-\(UUID().uuidString).mp4")
            let width = max(2, width / 2 * 2), height = max(2, height / 2 * 2)
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(width * height * 4, 4_000_000),
                                                  AVVideoExpectedSourceFrameRateKey: max(1, fps)]])
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true])
            guard writer.canAdd(input) else { throw Self.error("无法添加视频轨道") }
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? Self.error("无法启动录像") }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer; self.input = input; self.adaptor = adaptor; self.outputURL = url
            self.timeline = RecordingTimeline(startHostTime: hostTime)
            self.dimensions = CGSize(width: width, height: height)
            self.acceptedFrames = 0; self.failure = nil
        }
    }

    // Bounded queue; an overloaded encoder drops frames, not elapsed time.
    func append(image: CGImage, hostTime: Double) {
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async {
            defer { self.slots.signal() }
            guard let writer = self.writer, writer.status == .writing, let input = self.input,
                  input.isReadyForMoreMediaData, let adaptor = self.adaptor,
                  var clock = self.timeline, let seconds = clock.accept(hostTime: hostTime),
                  let pool = adaptor.pixelBufferPool else { return }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixel) == kCVReturnSuccess,
                  let pixel = pixel else { return }
            CVPixelBufferLockBaseAddress(pixel, [])
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            guard let address = CVPixelBufferGetBaseAddress(pixel),
                  let context = CGContext(data: address, width: Int(self.dimensions.width), height: Int(self.dimensions.height),
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
            context.draw(image, in: CGRect(origin: .zero, size: self.dimensions))
            if adaptor.append(pixel, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 60_000)) {
                self.timeline = clock; self.acceptedFrames += 1
            } else { self.failure = writer.error ?? Self.error("写入视频帧失败") }
        }
    }

    func finish(hostTime: Double, completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            guard let writer = self.writer, let url = self.outputURL, let clock = self.timeline else {
                completion(.failure(Self.error("当前没有录像"))); return
            }
            let count = self.acceptedFrames, failed = self.failure
            guard writer.status == .writing, count > 0, failed == nil else {
                let error = failed ?? writer.error ?? Self.error("没有可保存的视频帧")
                if writer.status == .writing { writer.cancelWriting() }
                self.writer = nil; self.input = nil; self.adaptor = nil; self.timeline = nil; self.outputURL = nil
                try? FileManager.default.removeItem(at: url)
                completion(.failure(error)); return
            }
            writer.endSession(atSourceTime: CMTime(seconds: clock.endSeconds(hostTime: hostTime), preferredTimescale: 60_000))
            self.input?.markAsFinished()
            // Keep ownership until finishWriting completes; reject overlapping sessions.
            writer.finishWriting {
                self.queue.async {
                    self.writer = nil; self.input = nil; self.adaptor = nil; self.timeline = nil; self.outputURL = nil
                    if writer.status == .completed && count > 0 && failed == nil { completion(.success(url)) }
                    else {
                        try? FileManager.default.removeItem(at: url)
                        completion(.failure(failed ?? writer.error ?? Self.error("没有可保存的视频帧")))
                    }
                }
            }
        }
    }
    private static func error(_ message: String) -> NSError {
        NSError(domain: "MoniconRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
