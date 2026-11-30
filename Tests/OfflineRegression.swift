import Foundation
import CoreGraphics
import AVFoundation

@main
struct OfflineRegression {
    static func close(_ a: Double, _ b: Double, _ tolerance: Double = 0.001) {
        precondition(abs(a - b) < tolerance, "Expected \(b), got \(a)")
    }
    static func main() throws {
        // Pixel-perfect means device pixels, not UIKit points.
        let native = PreviewGeometry.layout(source: CGSize(width: 1920, height: 1080),
            viewport: CGSize(width: 744, height: 1133), mode: .pixelPerfect, quarterTurns: 0,
            mirrorX: false, mirrorY: false, zoom: 1, pan: .zero, screenScale: 2)
        close(Double(native.visibleSize.width), 960)
        close(Double(native.visibleSize.height), 540)
        let rotated = PreviewGeometry.layout(source: CGSize(width: 1920, height: 1080),
            viewport: CGSize(width: 744, height: 1133), mode: .pixelPerfect, quarterTurns: 1,
            mirrorX: false, mirrorY: false, zoom: 1, pan: CGPoint(x: 99999, y: 99999), screenScale: 2)
        close(Double(rotated.visibleSize.width), 540)
        close(Double(rotated.visibleSize.height), 960)
        close(Double(rotated.clampedPan.x), 0)
        let fit = PreviewGeometry.layout(source: CGSize(width: 1920, height: 1080),
            viewport: CGSize(width: 800, height: 600), mode: .fit, quarterTurns: 0,
            mirrorX: false, mirrorY: false, zoom: 1, pan: CGPoint(x: 100, y: -100), screenScale: 2)
        close(Double(fit.visibleSize.width), 800); close(Double(fit.visibleSize.height), 450)
        close(Double(fit.clampedPan.x), 0); close(Double(fit.clampedPan.y), 0)
        let anchored = PreviewGeometry.anchoredPan(oldPan: .zero, anchorFromCenter: CGPoint(x: 100, y: 0), ratio: 2)
        close(Double(anchored.x), -100)
        let mirror = PreviewGeometry.layout(source: CGSize(width: 100, height: 100), viewport: CGSize(width: 100, height: 100),
            mode: .fit, quarterTurns: 0, mirrorX: true, mirrorY: false, zoom: 1, pan: .zero, screenScale: 1)
        let left = CGPoint(x: -50, y: 0).applying(mirror.transform)
        close(Double(left.x), 50)
        var timeline = RecordingTimeline(startHostTime: 100)
        precondition(timeline.accept(hostTime: 99) == nil)
        close(timeline.accept(hostTime: 100)!, 0)
        close(timeline.accept(hostTime: 100.5)!, 0.5)
        close(timeline.accept(hostTime: 102)!, 2)
        precondition(timeline.accept(hostTime: 101) == nil)
        precondition(timeline.accept(hostTime: .nan) == nil)
        close(timeline.endSeconds(hostTime: 103), 3)
        print("PASS: pixel geometry, rotation, mirror, pan bounds and dropped-frame timeline")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoniconTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.8, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = context.makeImage()!
        let recorder = CaptureRecorder()
        try recorder.start(width: 64, height: 64, fps: 30, hostTime: 100, directory: directory)
        // Intentional large gaps: output duration must stay 2s, not become 3/30s.
        for timestamp in [100.0, 100.5, 101.5] {
            recorder.append(image: image, hostTime: timestamp)
            Thread.sleep(forTimeInterval: 0.2)
        }
        let done = DispatchSemaphore(value: 0)
        var output: Result<URL, Error>?
        recorder.finish(hostTime: 102) { result in output = result; done.signal() }
        precondition(done.wait(timeout: .now() + 15) == .success, "Encoder did not finish")
        let url = try output!.get()
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(asset.duration)
        precondition(duration > 1.8 && duration < 2.2, "Dropped frames changed playback duration: \(duration)")
        precondition(asset.tracks(withMediaType: .video).count == 1)
        precondition(asset.tracks(withMediaType: .audio).isEmpty)
        print("PASS: actual H.264 MP4 duration \(duration)s despite sparse input frames")
    }
}
