import UIKit
import AVFoundation
import CoreImage

typealias FrameGenerator = () -> CGImage?
typealias LocalFrameDelivery = (_ hostTime: Double, _ generator: @escaping FrameGenerator) -> Void

private final class FrameTickProxy: NSObject {
    var tick: ((CADisplayLink) -> Void)?
    @objc func update(_ link: CADisplayLink) { tick?(link) }
}

final class LocalFrameSource {
    private var link: CADisplayLink?
    private var proxy: FrameTickProxy?
    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var generation: UInt = 0
    var muted = false { didSet { player?.isMuted = muted } }

    private func startTicker(fps: Int, tick: @escaping (CADisplayLink) -> Void) {
        let proxy = FrameTickProxy(); proxy.tick = tick
        let link = CADisplayLink(target: proxy, selector: #selector(FrameTickProxy.update(_:)))
        link.preferredFramesPerSecond = fps
        self.proxy = proxy; self.link = link
        link.add(to: .main, forMode: .common)
    }
    func stop() {
        generation &+= 1
        link?.invalidate(); link = nil; proxy?.tick = nil; proxy = nil
        player?.pause(); player = nil; output = nil; statusObserver = nil
        if let observer = endObserver { NotificationCenter.default.removeObserver(observer) }
        endObserver = nil
    }
    func startTest(width: Int, fps: Int, delivery: @escaping LocalFrameDelivery) {
        stop()
        let start = CACurrentMediaTime()
        startTicker(fps: fps) { link in
            let time = link.timestamp
            delivery(time) { Self.testImage(width: width, elapsed: max(0, time - start), fps: fps) }
        }
    }
    func startStill(_ image: CGImage, delivery: @escaping LocalFrameDelivery) {
        stop()
        startTicker(fps: 30) { link in delivery(link.timestamp) { image } }
    }
    func startVideo(url: URL, loop: Bool, delivery: @escaping LocalFrameDelivery,
                    ended: @escaping () -> Void, failed: @escaping (String) -> Void) {
        stop()
        let token = generation
        let asset = AVURLAsset(url: url)
        asset.loadValuesAsynchronously(forKeys: ["tracks", "playable"]) { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                var error: NSError?
                guard asset.statusOfValue(forKey: "tracks", error: &error) == .loaded,
                      asset.statusOfValue(forKey: "playable", error: &error) == .loaded,
                      asset.isPlayable, let track = asset.tracks(withMediaType: .video).first else {
                    failed(error?.localizedDescription ?? "文件没有可播放的视频轨道"); return
                }
                let transform = track.preferredTransform
                let item = AVPlayerItem(asset: asset)
                let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                item.add(output)
                let player = AVPlayer(playerItem: item); player.isMuted = self.muted
                self.player = player; self.output = output
                self.statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.generation == token, item.status == .failed else { return }
                        failed(item.error?.localizedDescription ?? "视频播放失败")
                    }
                }
                self.endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                    object: item, queue: .main) { [weak self] _ in
                        guard let self = self, self.generation == token else { return }
                        if loop {
                            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                                DispatchQueue.main.async {
                                    guard let self = self, self.generation == token else { return }
                                    self.player?.play()
                                }
                            }
                        } else { ended() }
                    }
                self.startTicker(fps: 60) { [weak self] link in
                    guard let self = self, self.generation == token else { return }
                    let time = output.itemTime(forHostTime: link.timestamp)
                    guard output.hasNewPixelBuffer(forItemTime: time),
                          let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
                    let host = link.timestamp
                    delivery(host) { [weak self] in
                        guard let self = self else { return nil }
                        let frame = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
                        let extent = frame.extent
                        guard extent.width > 0, extent.height > 0 else { return nil }
                        let scale = min(1, 4096 / max(extent.width, extent.height))
                        let normalized = frame.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        return self.context.createCGImage(normalized, from: normalized.extent.integral)
                    }
                }
                player.play()
            }
        }
    }

    private static func testImage(width: Int, elapsed: Double, fps: Int) -> CGImage? {
        let w = CGFloat(width), h = w * 9 / 16
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { renderer in
            let c = renderer.cgContext
            UIColor(white: 0.055, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let colors: [UIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue, .black]
            for (i, color) in colors.enumerated() {
                color.setFill(); c.fill(CGRect(x: CGFloat(i) * w / 8, y: 0, width: w / 8 + 1, height: h * 0.2))
            }
            c.setStrokeColor(UIColor(white: 0.25, alpha: 1).cgColor); c.setLineWidth(1)
            for x in stride(from: CGFloat(0), through: w, by: 40) { c.move(to: CGPoint(x: x, y: h * 0.2)); c.addLine(to: CGPoint(x: x, y: h)) }
            for y in stride(from: h * 0.2, through: h, by: 40) { c.move(to: CGPoint(x: 0, y: y)); c.addLine(to: CGPoint(x: w, y: y)) }; c.strokePath()
            let title = String(format: "%.3f s  |  %d × %d  |  target %d FPS", elapsed, width, Int(h), fps)
            (title as NSString).draw(at: CGPoint(x: 32, y: h * 0.27), withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: w / 33, weight: .medium), .foregroundColor: UIColor.white])
            for (i, size) in [12, 16, 24, 32].enumerated() {
                ("细字测试 AaBb 0123456789 | univulcal" as NSString).draw(at: CGPoint(x: 32, y: h * 0.4 + CGFloat(i) * 48),
                    withAttributes: [.font: UIFont.systemFont(ofSize: CGFloat(size)), .foregroundColor: UIColor.white])
            }
            let x = 30 + CGFloat((elapsed * 180).truncatingRemainder(dividingBy: Double(w - 120)))
            UIColor.cyan.setFill(); c.fill(CGRect(x: x, y: h * 0.84, width: 72, height: 36))
            c.setStrokeColor(UIColor.orange.cgColor); c.setLineWidth(3)
            c.stroke(CGRect(x: 1.5, y: 1.5, width: w - 3, height: h - 3))
            for i in 0..<200 {
                c.setFillColor((i % 2 == 0 ? UIColor.white : UIColor.black).cgColor)
                c.fill(CGRect(x: w - 230 + CGFloat(i), y: h * 0.4, width: 1, height: h * 0.32))
            }
            ("TOP LEFT  ↖" as NSString).draw(at: CGPoint(x: 12, y: 10), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 20), .foregroundColor: UIColor.black])
        }.cgImage
    }
}
