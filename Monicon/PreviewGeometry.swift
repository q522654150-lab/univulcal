import Foundation
import CoreGraphics

enum VideoDisplayMode: String, CaseIterable, Codable, Identifiable {
    case fit, fill, stretch, pixelPerfect
    var id: String { rawValue }
    var localizedTitle: String {
        switch self { case .fit: return "适应窗口"; case .fill: return "填满（裁切）"
        case .stretch: return "拉伸"; case .pixelPerfect: return "1:1 像素" }
    }
}

struct PreviewLayout {
    let transform: CGAffineTransform
    let center: CGPoint
    let visibleSize: CGSize
    let clampedPan: CGPoint
}

enum PreviewGeometry {
    static func layout(source: CGSize, viewport: CGSize, mode: VideoDisplayMode,
                       quarterTurns: Int, mirrorX: Bool, mirrorY: Bool,
                       zoom: CGFloat, pan: CGPoint, screenScale: CGFloat) -> PreviewLayout {
        let turns = ((quarterTurns % 4) + 4) % 4
        let source = CGSize(width: max(1, source.width), height: max(1, source.height))
        let oriented = turns % 2 == 0 ? source : CGSize(width: source.height, height: source.width)
        let vw = max(1, viewport.width), vh = max(1, viewport.height)
        let fitX = vw / oriented.width, fitY = vh / oriented.height
        let sx: CGFloat, sy: CGFloat
        switch mode {
        case .fit: sx = min(fitX, fitY); sy = sx
        case .fill: sx = max(fitX, fitY); sy = sx
        case .stretch: sx = fitX; sy = fitY
        case .pixelPerfect: sx = 1 / max(1, screenScale); sy = sx
        }
        let z = min(8, max(1, zoom))
        let size = CGSize(width: oriented.width * sx * z, height: oriented.height * sy * z)
        let limitX = max(0, (size.width - vw) / 2), limitY = max(0, (size.height - vh) / 2)
        let clamped = CGPoint(x: min(limitX, max(-limitX, pan.x)), y: min(limitY, max(-limitY, pan.y)))
        let transform = CGAffineTransform(scaleX: mirrorX ? -1 : 1, y: mirrorY ? -1 : 1)
            .concatenating(CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2))
            .concatenating(CGAffineTransform(scaleX: sx * z, y: sy * z))
        return PreviewLayout(transform: transform, center: CGPoint(x: vw / 2 + clamped.x, y: vh / 2 + clamped.y),
                             visibleSize: size, clampedPan: clamped)
    }
    static func anchoredPan(oldPan: CGPoint, anchorFromCenter: CGPoint, ratio: CGFloat) -> CGPoint {
        CGPoint(x: (oldPan.x - anchorFromCenter.x) * ratio + anchorFromCenter.x,
                y: (oldPan.y - anchorFromCenter.y) * ratio + anchorFromCenter.y)
    }
}

// Timestamp generation never counts accepted frames: dropped frames retain their time gaps.
struct RecordingTimeline {
    let startHostTime: Double
    private(set) var lastSeconds: Double = -1
    mutating func accept(hostTime: Double) -> Double? {
        let elapsed = hostTime - startHostTime
        guard elapsed.isFinite, elapsed >= 0, elapsed > lastSeconds else { return nil }
        lastSeconds = elapsed
        return elapsed
    }
    func endSeconds(hostTime: Double) -> Double {
        max(max(0, hostTime - startHostTime), lastSeconds + 1.0 / 600)
    }
}
