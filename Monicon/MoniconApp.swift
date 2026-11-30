import SwiftUI

@main
struct MoniconApp: App {
    @UIApplicationDelegateAdaptor(MoniconAppDelegate.self) private var appDelegate
    @StateObject private var capture: CaptureSessionManager
    init() {
        MoniconDiagnostics.install()
        _capture = StateObject(wrappedValue: CaptureSessionManager())
    }
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(capture).environmentObject(capture.preferences).preferredColorScheme(.dark)
        }
    }
}
