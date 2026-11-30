import SwiftUI
import UIKit

struct ViewerConfiguration: Codable {
    var displayMode: VideoDisplayMode = .fit
    var zoom: Double = 1
    var panX: Double = 0
    var panY: Double = 0
    var rotation = 0
    var mirrorX = false
    var mirrorY = false
    var orientation = "auto"
    var previewScale = 100
    var audio = true
    var policy = "smooth"
    var encoding = "Auto"
    var source = "usb"
    var testFPS = 30
    var testWidth = 1280
    var loopVideo = true
    var imageFilename = ""
    var videoFilename = ""
    var selectedModeID = ""
    var logMode = false
}

final class ViewerPreferences: ObservableObject {
    @Published var value: ViewerConfiguration { didSet { save() } }
    private let key = "univulcal.viewer.v3"
    init(defaults: UserDefaults = .standard) {
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(ViewerConfiguration.self, from: data) {
            value = saved
        } else { value = ViewerConfiguration() }
        value.zoom = min(8, max(1, value.zoom.isFinite ? value.zoom : 1))
        value.panX = value.panX.isFinite ? value.panX : 0
        value.panY = value.panY.isFinite ? value.panY : 0
        value.rotation = ((value.rotation % 4) + 4) % 4
        value.previewScale = [25, 50, 75, 100].contains(value.previewScale) ? value.previewScale : 100
        value.testFPS = value.testFPS == 60 ? 60 : 30
        value.testWidth = value.testWidth == 1920 ? 1920 : 1280
    }
    func save() {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
    func resetView() { value.zoom = 1; value.panX = 0; value.panY = 0 }
    func restoreDefaults() {
        let image = value.imageFilename, video = value.videoFilename
        value = ViewerConfiguration()
        value.imageFilename = image; value.videoFilename = video
        OrientationPolicy.apply("auto")
    }
}

enum OrientationPolicy {
    static var mask: UIInterfaceOrientationMask = .all
    private static var currentLock: String?
    static func apply(_ lock: String) {
        guard currentLock != lock else { return }
        currentLock = lock
        switch lock { case "portrait": mask = .portrait
        case "landscape": mask = .landscape
        default: mask = .all }
        UIViewController.attemptRotationToDeviceOrientation()
    }
}
final class MoniconAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationPolicy.mask
    }
}
