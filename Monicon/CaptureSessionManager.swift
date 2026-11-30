import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

enum InputSource: String, CaseIterable, Identifiable {
    case usb, test, image, video
    var id: String { rawValue }
    var title: String {
        switch self { case .usb: return "USB 采集卡"; case .test: return "动态测试图"
        case .image: return "本地图片"; case .video: return "本地视频" }
    }
}
struct UVCMode: Codable, Identifiable {
    let id: String; let width: Int; let height: Int; let fps: Double; let encoding: String
    var title: String { "\(width) × \(height) · \(String(format: "%.2f", fps)) fps · \(encoding)" }
}
struct FrameCounts {
    var received = 0, generated = 0, displayed = 0, dropped = 0, invalid = 0
}
final class CaptureSessionManager: NSObject, ObservableObject {
    let preferences = ViewerPreferences()
    @Published var isRunning = false
    @Published var isOpening = false
    @Published var isRecovering = false
    @Published var status = "选择输入源后开始"
    @Published var modes: [UVCMode] = []
    @Published var deviceName = "未连接采集卡"
    @Published var selectedModeID = "" { didSet {
        if preferences.value.selectedModeID != selectedModeID { preferences.value.selectedModeID = selectedModeID }
    } }
    @Published var isImporting = false
    private var importID = UUID()
    @Published var actualFPS = 0
    @Published var activeMode = ""
    @Published var isRecording = false
    @Published var isFinishingRecording = false
    @Published var lastAction = ""
    @Published var frameSize = CGSize.zero
    @Published var lastRecordingURL: URL?
    let directPreviewLayer = CALayer()
    private(set) var directImage: CGImage?
    var inputSource: InputSource { InputSource(rawValue: preferences.value.source) ?? .usb }
    var captureBusy: Bool { isRunning || isOpening || isRecovering }

    private let backend = MNDirectUVCBackend()
    private let audio = CaptureCardAudioRouter()
    private let local = LocalFrameSource()
    private let recorder = CaptureRecorder()
    private let renderQueue = DispatchQueue(label: "monicon.frames", qos: .userInitiated)
    private let logQueue = DispatchQueue(label: "monicon.logs")
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let gate = NSLock()
    private var counts = FrameCounts()
    private var pending = false
    private var renderEnabled = false
    private var renderToken: UInt = 0
    private var previewScale = 100
    private var renderSource: InputSource = .usb
    private var wantsCapture = false
    private var retries = 0
    private var epoch: UInt = 0
    private var beganAt = 0.0
    private var lastFrameAt = 0.0
    private var lastFPSTime = CACurrentMediaTime()
    private var lastFPSCount = 0
    private var nominalFPS: Int32 = 30
    private var recoveryWork: DispatchWorkItem?
    private var healthTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var settingsSubscription: AnyCancellable?
    private var events: [String] = []
    private var activeSource: InputSource = .usb
    private var backgroundPaused = false

    override init() {
        super.init()
        backend.delegate = self
        selectedModeID = preferences.value.selectedModeID
        OrientationPolicy.apply(preferences.value.orientation)
        settingsSubscription = preferences.$value.sink { [weak self] config in
            guard let self = self else { return }
            self.gate.lock(); self.previewScale = config.displayMode == .pixelPerfect ? 100 : config.previewScale; self.gate.unlock()
            if config.displayMode == .pixelPerfect, let image = self.directImage {
                self.directPreviewLayer.contents = image
            }
            self.local.muted = !config.audio
            OrientationPolicy.apply(config.orientation)
        }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkHealth() }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.wantsCapture else { return }
                self.backgroundPaused = true
                self.suspend()
                self.status = "已暂停，返回应用后恢复"
            })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.backgroundPaused, self.wantsCapture else { return }
                self.backgroundPaused = false; self.openSource()
            })
        log("app", "ready 0.3.0; source=\(inputSource.rawValue)")
    }
    private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var importedURL: URL? {
        let name = inputSource == .image ? preferences.value.imageFilename : preferences.value.videoFilename
        guard !name.isEmpty, name == (name as NSString).lastPathComponent else { return nil }
        let url = documents.appendingPathComponent("ImportedMedia").appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func selectInput(_ source: InputSource) {
        importID = UUID(); isImporting = false
        if captureBusy { stop() }
        preferences.value.source = source.rawValue
        directImage = nil; directPreviewLayer.contents = nil; frameSize = .zero; activeMode = ""
        preferences.resetView()
        status = source == .usb ? "连接采集卡后开始" : "\(source.title)已选择"
        if source == .usb { refreshDevices() }
    }
    func refreshDevices() {
        guard inputSource == .usb, !captureBusy else { return }
        status = "正在读取采集卡模式…"; backend.refreshModes()
    }
    func start() {
        guard !captureBusy, !isImporting else { return }
        wantsCapture = true; retries = 0
        backgroundPaused = UIApplication.shared.applicationState == .background
        if !backgroundPaused { openSource() }
    }
    private func openSource() {
        guard wantsCapture, UIApplication.shared.applicationState != .background else { return }
        recoveryWork?.cancel(); recoveryWork = nil
        epoch &+= 1
        let token = epoch
        activeSource = inputSource
        gate.lock()
        renderToken = token; renderEnabled = true; renderSource = activeSource; counts = FrameCounts()
        gate.unlock()
        beganAt = CACurrentMediaTime(); lastFrameAt = 0
        lastFPSTime = beganAt; lastFPSCount = 0; actualFPS = 0
        isOpening = true; isRecovering = false; isRunning = false
        activeMode = ""; frameSize = .zero; directImage = nil; directPreviewLayer.contents = nil
        UIApplication.shared.isIdleTimerDisabled = true
        log("source.start", activeSource.rawValue)
        let delivery: LocalFrameDelivery = { [weak self] hostTime, generator in
            self?.submit(hostTime: hostTime, token: token, generator: generator)
        }
        switch activeSource {
        case .usb:
            status = retries == 0 ? "正在打开采集卡…" : "正在重连（\(retries)/3）…"
            backend.start(withModeID: selectedModeID, policy: preferences.value.policy,
                          encoding: preferences.value.encoding, retry: UInt(retries))
        case .test:
            nominalFPS = Int32(preferences.value.testFPS)
            activeMode = "\(preferences.value.testWidth) × \(preferences.value.testWidth * 9 / 16) · 目标 \(nominalFPS) FPS"
            local.startTest(width: preferences.value.testWidth, fps: Int(nominalFPS), delivery: delivery)
            isOpening = false; isRunning = true; status = "动态测试图运行中"
        case .image:
            guard let url = importedURL else { sourceFailed("请先导入一张图片"); return }
            renderQueue.async { [weak self] in
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096]
                let source = CGImageSourceCreateWithURL(url as CFURL, nil)
                let image = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
                DispatchQueue.main.async {
                    guard let self = self, self.wantsCapture, self.epoch == token else { return }
                    guard let image = image else { self.sourceFailed("无法读取图片，请重新导入"); return }
                    self.nominalFPS = 30
                    self.local.startStill(image, delivery: delivery)
                    self.isOpening = false; self.isRunning = true; self.status = "本地图片已打开"
                }
            }
        case .video:
            guard let url = importedURL else { sourceFailed("请先导入一个视频"); return }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            local.muted = !preferences.value.audio; nominalFPS = 30
            local.startVideo(url: url, loop: preferences.value.loopVideo, delivery: delivery,
                ended: { [weak self] in
                    guard let self = self, self.epoch == token else { return }
                    self.stop(); self.status = "视频播放完毕"
                }, failed: { [weak self] message in
                    guard let self = self, self.epoch == token else { return }; self.sourceFailed(message)
                })
            isOpening = false; isRunning = true; status = "正在读取本地视频…"
        }
    }
    func stop() {
        wantsCapture = false; backgroundPaused = false; suspend(); status = "已停止"
    }
    private func suspend() {
        epoch &+= 1
        gate.lock(); renderEnabled = false; renderToken = epoch; gate.unlock()
        recoveryWork?.cancel(); recoveryWork = nil
        local.stop(); backend.stop(); audio.stop()
        if isRecording { finishRecording() }
        isRunning = false; isOpening = false; isRecovering = false; actualFPS = 0
        UIApplication.shared.isIdleTimerDisabled = false
        log("source.stop", activeSource.rawValue)
    }
    private func sourceFailed(_ message: String) {
        wantsCapture = false; suspend(); status = message; log("ERROR.source", message)
    }
    private func recover(_ reason: String) {
        guard wantsCapture else { return }
        log("ERROR.usb", reason); suspend()
        guard retries < 3 else { wantsCapture = false; status = "\(reason)；已停止重试，请检查连接后开始"; return }
        retries += 1; isRecovering = true; status = "\(reason)；2 秒后重连（\(retries)/3）"
        let token = epoch
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantsCapture, self.epoch == token else { return }; self.openSource()
        }
        recoveryWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
    private func checkHealth() {
        let now = CACurrentMediaTime()
        gate.lock(); let snapshot = counts; gate.unlock()
        if now - lastFPSTime >= 1 {
            actualFPS = isRunning ? Int((Double(snapshot.displayed - lastFPSCount) / (now - lastFPSTime)).rounded()) : 0
            lastFPSCount = snapshot.displayed; lastFPSTime = now
        }
        guard wantsCapture, !isRecovering, !backgroundPaused else { return }
        if activeSource == .usb {
            if isOpening && now - beganAt > 10 { recover("打开采集卡超时") }
            else if isRunning && lastFrameAt == 0 && now - beganAt > 6 { recover("USB 已打开但没有可解码画面") }
            else if isRunning && lastFrameAt > 0 && now - lastFrameAt > 4 { recover("画面中断或采集卡断开") }
        } else if lastFrameAt == 0 && now - beganAt > 15 {
            sourceFailed("未能读取本地画面，请检查文件格式")
        }
    }
    private func submit(hostTime: Double, token: UInt, generator: @escaping FrameGenerator) {
        gate.lock()
        guard renderEnabled, renderToken == token else { gate.unlock(); return }
        counts.received += 1
        guard !pending else { counts.dropped += 1; gate.unlock(); return }
        pending = true; let scale = previewScale; gate.unlock()
        renderQueue.async { [weak self] in
            guard let self = self else { return }
            autoreleasepool {
                guard let image = generator() else {
                    self.gate.lock(); self.counts.invalid += 1; self.pending = false; self.gate.unlock(); return
                }
                self.gate.lock(); let valid = self.renderEnabled && self.renderToken == token
                if valid { self.counts.generated += 1 }; self.gate.unlock()
                guard valid else { self.gate.lock(); self.pending = false; self.gate.unlock(); return }
                var preview = image
                if scale < 100 {
                    let factor = CGFloat(max(25, scale)) / 100
                    let ci = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: factor, y: factor))
                    if let scaled = self.context.createCGImage(ci, from: ci.extent.integral) { preview = scaled }
                }
                DispatchQueue.main.async {
                    defer { self.gate.lock(); self.pending = false; self.gate.unlock() }
                    guard self.wantsCapture, self.epoch == token else { return }
                    self.lastFrameAt = CACurrentMediaTime()
                    self.directImage = image
                    let size = CGSize(width: image.width, height: image.height)
                    if self.frameSize != size {
                        self.frameSize = size
                        self.log("frame.size", "\(image.width)x\(image.height)")
                    }
                    if self.activeMode.isEmpty { self.activeMode = "\(image.width) × \(image.height)" }
                    let status = "\(self.activeSource.title) · \(self.activeMode)"
                    if self.status != status { self.status = status }
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    self.directPreviewLayer.contents = preview
                    CATransaction.commit()
                    self.gate.lock(); self.counts.displayed += 1; self.gate.unlock()
                    if self.isRecording { self.recorder.append(image: image, hostTime: hostTime) }
                }
            }
        }
    }
    func importMedia(_ url: URL) {
        if captureBusy { stop() }
        importID = UUID(); let requestID = importID
        isImporting = true; lastAction = "正在导入…"
        let access = url.startAccessingSecurityScopedResource()
        let directory = documents.appendingPathComponent("ImportedMedia", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension)
            let isVideo = type?.conforms(to: .movie) == true
            guard isVideo || type?.conforms(to: .image) == true else { throw Self.error("请选择图片或视频文件") }
            let name = UUID().uuidString + "." + url.pathExtension.lowercased()
            let destination = directory.appendingPathComponent(name)
            // Copy while the file provider's access scope is held; release only after the copy completes.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    DispatchQueue.main.async {
                        guard let self = self, self.importID == requestID else { return }
                        if isVideo { self.preferences.value.videoFilename = name }
                        else { self.preferences.value.imageFilename = name }
                        self.isImporting = false
                        self.selectInput(isVideo ? .video : .image)
                        self.lastAction = "导入完成"; self.start()
                    }
                } catch { DispatchQueue.main.async {
                    guard let self = self, self.importID == requestID else { return }
                    self.isImporting = false; self.lastAction = "导入失败：\(error.localizedDescription)"
                } }
            }
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }; isImporting = false; lastAction = error.localizedDescription
        }
    }
    func setAudioEnabled(_ enabled: Bool) {
        preferences.value.audio = enabled; local.muted = !enabled
        guard activeSource == .usb, isRunning else { return }
        if enabled { startUSBAudio() } else { audio.stop() }
    }
    private func startUSBAudio() {
        guard AVAudioSession.sharedInstance().recordPermission == .granted else {
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self, self.isRunning, self.activeSource == .usb, self.preferences.value.audio else { return }
                    if granted { self.startUSBAudio() } else { self.lastAction = "视频可用；USB 声音权限未开启" }
                }
            }
            return
        }
        do { try audio.start() }
        catch { lastAction = "视频可用；USB 声音不可用"; log("ERROR.audio", error.localizedDescription) }
    }
    func toggleRecording() {
        if isRecording { finishRecording(); return }
        guard !isFinishingRecording, isRunning, let image = directImage else { lastAction = "等待画面后才能录制"; return }
        do {
            try recorder.start(width: image.width, height: image.height, fps: nominalFPS,
                hostTime: CACurrentMediaTime(), directory: documents.appendingPathComponent("Recordings"))
            isRecording = true; lastAction = "录像中（无音频）"; log("recording", "started with host-clock timestamps")
        } catch { lastAction = "录像启动失败：\(error.localizedDescription)"; log("ERROR.recording", error.localizedDescription) }
    }
    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false; isFinishingRecording = true; lastAction = "正在完成录像…"
        recorder.finish(hostTime: CACurrentMediaTime()) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .failure(let error):
                    self.isFinishingRecording = false; self.lastAction = "录像失败：\(error.localizedDescription)"
                    self.log("ERROR.recording", error.localizedDescription)
                case .success(let url):
                    self.lastRecordingURL = url
                    self.saveVideoToPhotos(url)
                }
            }
        }
    }
    private func saveVideoToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] permission in
            guard permission == .authorized || permission == .limited else {
                DispatchQueue.main.async { self?.isFinishingRecording = false; self?.lastAction = "录像已保存到文件；照片权限未开启" }; return
            }
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) }) { success, error in
                DispatchQueue.main.async {
                    self?.isFinishingRecording = false
                    self?.lastAction = success ? "录像已保存到照片和文件（无音频）" : "录像已保存到文件；照片写入失败"
                    if let error = error { self?.log("ERROR.photos", error.localizedDescription) }
                }
            }
        }
    }
    func takeScreenshot() {
        guard let cg = directImage else { lastAction = "暂无画面可截图"; return }
        let image = UIImage(cgImage: cg)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] permission in
            guard permission == .authorized || permission == .limited else {
                DispatchQueue.main.async { self?.lastAction = "照片权限未开启" }; return
            }
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAsset(from: image) }) { success, error in
                DispatchQueue.main.async {
                    self?.lastAction = success ? "原始画面截图已保存" : "截图保存失败"
                    if let error = error { self?.log("ERROR.photos", error.localizedDescription) }
                }
            }
        }
    }
    func diagnosticsText() -> String {
        gate.lock(); let snapshot = counts; gate.unlock()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let config = preferences.value
        return """
        univulcal 诊断报告
        日期：\(ISO8601DateFormatter().string(from: Date()))
        应用：\(version)；系统：\(UIDevice.current.systemVersion)；设备：\(UIDevice.current.model)
        选择输入：\(inputSource.title)；活动输入：\(activeSource.title)
        状态：\(status)
        设备：\(deviceName)
        选择模式：\(selectedModeID.isEmpty ? "自动" : selectedModeID)
        实际模式：\(activeMode)
        模式策略：\(config.policy)；格式：\(config.encoding)
        画面：\(Int(frameSize.width))x\(Int(frameSize.height))；预览：\(config.previewScale)%
        显示模式：\(config.displayMode.rawValue)；缩放：\(config.zoom)；旋转：\(config.rotation * 90)°
        镜像：H=\(config.mirrorX), V=\(config.mirrorY)；方向锁定：\(config.orientation)
        共用入口收到：\(snapshot.received)；生成/解码成功：\(snapshot.generated)；显示：\(snapshot.displayed)
        处理忙跳过：\(snapshot.dropped)；无效画面：\(snapshot.invalid)；显示 FPS：\(actualFPS)
        USB 重连次数：\(retries)/3；设备报告的模式数：\(modes.count)
        录像：\(isRecording ? "进行中" : "停止")；音轨：当前版本不录音频
        说明：以上统计位于应用共用画面入口，不代表 USB 全部原始包、端到端延迟或硬件兼容性结论。

        设备可用模式：
        \(modes.map(\.title).joined(separator: "\n"))

        最近事件（最多 200 条）：
        \(events.joined(separator: "\n"))
        """
    }
    func exportDiagnostics() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("univulcal-diagnostics-\(UUID().uuidString).txt")
        do { try diagnosticsText().write(to: url, atomically: true, encoding: .utf8); return url }
        catch { lastAction = "导出失败：\(error.localizedDescription)"; return nil }
    }
    func log(_ section: String, _ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(section)] \(message)"
        events.append(line); if events.count > 200 { events.removeFirst(events.count - 200) }
        guard preferences.value.logMode || section.hasPrefix("ERROR") else { return }
        let url = documents.appendingPathComponent("monicon.log")
        logQueue.async {
            guard let data = (line + "\n").data(using: .utf8) else { return }
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
                    if (try handle.seekToEnd()) > 1_048_576 { try handle.truncate(atOffset: 0); try handle.seek(toOffset: 0) }
                    try handle.write(contentsOf: data)
                } else { try data.write(to: url) }
            } catch { print("Diagnostic log write failed: \(error)") }
        }
    }
    private static func error(_ message: String) -> NSError {
        NSError(domain: "MoniconInput", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

extension CaptureSessionManager: MNDirectUVCBackendDelegate {
    func uvcBackendDidDiscoverModesJSON(_ json: String, deviceName name: String) {
        guard let data = json.data(using: .utf8), let found = try? JSONDecoder().decode([UVCMode].self, from: data) else { return }
        modes = found.sorted { a, b in
            if a.width * a.height != b.width * b.height { return a.width * a.height > b.width * b.height }
            if a.fps != b.fps { return a.fps > b.fps }; return a.encoding < b.encoding
        }
        deviceName = name
        if inputSource == .usb && !captureBusy { status = "已找到 \(found.count) 个采集模式" }
        log("usb.modes", "device=\(name); count=\(found.count)")
    }
    func uvcBackendDidSelectModeID(_ modeID: String) { activeMode = modes.first { $0.id == modeID }?.title ?? modeID }
    func uvcBackendDidStart(withWidth width: UInt, height: UInt, fps: UInt) {
        guard wantsCapture, activeSource == .usb else { backend.stop(); return }
        isOpening = false; isRunning = true; beganAt = CACurrentMediaTime(); nominalFPS = Int32(max(1, fps))
        if activeMode.isEmpty { activeMode = "\(width) × \(height) · \(fps) fps" }
        status = "USB 已打开，等待第一帧…"; log("usb.open", activeMode)
        if preferences.value.audio { startUSBAudio() }
    }
    func uvcBackendDidReceiveRGB(_ rgb: Data, width: UInt, height: UInt) {
        gate.lock(); let token = renderToken, enabled = renderEnabled && renderSource == .usb; gate.unlock()
        guard enabled, width > 0, height > 0, width <= 4096, height <= 2160,
              rgb.count >= Int(width * height * 3) else { return }
        submit(hostTime: CACurrentMediaTime(), token: token) {
            guard let provider = CGDataProvider(data: rgb as CFData) else { return nil }
            return CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: Int(width) * 3, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }
    func uvcBackendDidFail(_ message: String) {
        guard inputSource == .usb else { return }
        if wantsCapture { recover(message) }
        else { modes = []; deviceName = "未连接采集卡"; status = message; log("ERROR.usb", message) }
    }
}
