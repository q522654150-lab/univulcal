import AVFoundation
import Combine
import CoreMedia
import CoreGraphics
import Photos
import UIKit
import CoreImage

enum VideoDisplayMode: String, CaseIterable, Identifiable {
    case fit
    case stretch
    case fill

    var id: String { rawValue }
    var localizedTitle: String { NSLocalizedString("display.\(rawValue)", comment: "") }
}

struct UVCMode: Codable, Identifiable {
    let id: String
    let width: Int
    let height: Int
    let fps: Double
    let encoding: String
    var title: String { "\(width) × \(height) · \(String(format: "%.2f", fps)) fps · \(encoding)" }
}

final class CaptureSessionManager: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var status = "Connect a UVC capture card"
    @Published var selectedResolution = "Auto"
    @Published var selectedFrameRate = "Auto"
    @Published var devices: [AVCaptureDevice] = []
    // Frame updates go directly to a composited layer, without rebuilding SwiftUI every frame.
    private(set) var directImage: CGImage?
    let directPreviewLayer = CALayer()
    @Published var modes: [UVCMode] = []
    @Published var deviceName = "未连接采集卡"
    @Published var selectedModeID = ""
    @Published var capturePolicy = "smooth"
    @Published var selectedEncoding = "Auto"
    @Published var isOpening = false
    @Published var isRecovering = false
    @Published var actualFPS = 0
    @Published var activeMode = ""
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var wantsCapture = false
    private var retries = 0
    private var sessionEpoch: UInt = 0
    private var recoveryWork: DispatchWorkItem?
    private var monitorTimer: Timer?
    private var beganAt = 0.0
    private var lastFrameAt = 0.0
    private var frameCount = 0
    private var fpsTick = CACurrentMediaTime()
    private var activeFPS: Int32 = 60
    private var observers: [NSObjectProtocol] = []
    var captureBusy: Bool { isRunning || isOpening || isRecovering }
    @Published var usesDirectUVC = true
    @Published var displayMode: VideoDisplayMode = .fit {
        didSet { if oldValue != displayMode { log("video.display", "mode=\(displayMode.rawValue)") } }
    }
    @Published var resolutionScale = 100 {
        didSet { if oldValue != resolutionScale { log("video.scale", "scale=\(resolutionScale)%") } }
    }
    @Published var audioEnabled = true
    @Published var isRecording = false
    @Published var lastAction = ""
    @Published var logMode = false

    private let directBackend = MNDirectUVCBackend()
    private let captureCardAudio = CaptureCardAudioRouter()
    private let recorder = CaptureRecorder()
    private var currentFrameWidth = 0
    private var currentFrameHeight = 0
    private var logTimer: Timer?
    private var lastLoggedFrameSize = ""

    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let audioEngine = AVAudioEngine()
    private let audioPlayer = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "monicon.capture", qos: .userInteractive)

    let resolutionScales = [25, 50, 75, 100]
    let frameRates = ["Auto", "60 fps", "30 fps", "24 fps"]

    override init() {
        super.init()
        directBackend.delegate = self
        refreshDevices()
        session.sessionPreset = .high
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        audioOutput.setSampleBufferDelegate(self, queue: queue)
        audioEngine.attach(audioPlayer)
        audioEngine.connect(audioPlayer, to: audioEngine.mainMixerNode, format: nil)
        audioEngine.prepare()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.checkCaptureHealth()
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.wantsCapture else { return }
                self.suspendCapture()
                self.status = "已暂停，返回应用后恢复采集"
            })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.wantsCapture, !self.isRunning, !self.isOpening else { return }
                self.openDirectCapture()
            })
        log("manager", "ready")
    }

    func setLogMode(_ enabled: Bool) {
        logMode = enabled
        logTimer?.invalidate()
        logTimer = nil
        if enabled {
            logTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.log("heartbeat", "ok")
            }
            log("log.mode", "enabled; file=Documents/monicon.log")
        }
    }

    private func log(_ section: String, _ message: String) {
        let isError = section.hasPrefix("ERROR") || message.hasPrefix("ERROR")
        guard logMode || isError else { return }
        let level = isError ? "error" : "log"
        let line = "[Monicon][\(level)][\(section)] \(message)"
        print(line)
        do {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = documents.appendingPathComponent("monicon.log")
            let data = (line + "\n").data(using: .utf8) ?? Data()
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            print("[Monicon][error][log.file] \(error.localizedDescription)")
        }
    }

    func refreshDevices() {
        if usesDirectUVC {
            guard !isOpening, !isRecovering else { return }
            directBackend.refreshModes()
        } else {
            devices = AVCaptureDevice.devices(for: .video)
        }
    }

    private func openDirectCapture() {
        guard wantsCapture, UIApplication.shared.applicationState != .background else { return }
        recoveryWork?.cancel()
        recoveryWork = nil
        sessionEpoch &+= 1
        beganAt = CACurrentMediaTime()
        lastFrameAt = 0
        frameCount = 0
        actualFPS = 0
        fpsTick = beganAt
        isOpening = true
        isRecovering = false
        isRunning = false
        status = retries == 0 ? "正在打开采集卡…" : "正在重连（\(retries)/3）…"
        directBackend.start(withModeID: selectedModeID, policy: capturePolicy, encoding: selectedEncoding, retryIndex: UInt(retries))
    }

    private func suspendCapture() {
        sessionEpoch &+= 1
        recoveryWork?.cancel()
        recoveryWork = nil
        directBackend.stop()
        captureCardAudio.stop()
        if isRecording { finishRecording() }
        isOpening = false
        isRecovering = false
        isRunning = false
        actualFPS = 0
        directImage = nil
        directPreviewLayer.contents = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func recoverCapture(_ reason: String) {
        guard wantsCapture else { return }
        log("ERROR.recovery", reason)
        suspendCapture()
        guard retries < 3 else {
            wantsCapture = false
            status = "\(reason)；已停止自动重试，请检查连接后重新开始"
            return
        }
        retries += 1
        isRecovering = true
        status = "\(reason)；2 秒后重连（\(retries)/3）"
        let epoch = sessionEpoch
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantsCapture, self.sessionEpoch == epoch else { return }
            self.openDirectCapture()
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func checkCaptureHealth() {
        guard wantsCapture, !isRecovering else { return }
        let now = CACurrentMediaTime()
        if isOpening && now - beganAt > 10 {
            recoverCapture("打开采集卡超时")
        } else if isRunning && lastFrameAt == 0 && now - beganAt > 6 {
            recoverCapture("USB 已打开，但未收到可解码画面；请检查 HDMI 信号")
        } else if isRunning && lastFrameAt > 0 && now - lastFrameAt > 4 {
            recoverCapture("画面中断或采集卡已断开")
        }
        let elapsed = now - fpsTick
        if elapsed >= 1 {
            actualFPS = Int((Double(frameCount) / elapsed).rounded())
            frameCount = 0
            fpsTick = now
        }
    }

    func start(device: AVCaptureDevice? = nil) {
        log("capture.start", "requested; directUVC=\(usesDirectUVC)")
        if usesDirectUVC {
            guard !captureBusy else { return }
            wantsCapture = true
            retries = 0
            openDirectCapture()
            return
        }

        queue.async {
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.outputs.forEach { self.session.removeOutput($0) }
            let videoDevice = device ?? self.devices.first
            guard let videoDevice,
                  let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
                  self.session.canAddInput(videoInput) else {
                DispatchQueue.main.async { self.status = "No compatible UVC video input" }
                return
            }
            self.session.addInput(videoInput)
            if let audioDevice = AVCaptureDevice.devices(for: .audio).first,
               let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
               self.session.canAddInput(audioInput) {
                self.session.addInput(audioInput)
            }
            if self.session.canAddOutput(self.videoOutput) { self.session.addOutput(self.videoOutput) }
            if self.session.canAddOutput(self.audioOutput) { self.session.addOutput(self.audioOutput) }
            self.applyFormat(to: videoDevice)
            self.session.startRunning()
            if self.audioEnabled {
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .gameChat, options: [.allowBluetooth, .defaultToSpeaker])
                try? AVAudioSession.sharedInstance().setActive(true)
                try? self.audioEngine.start()
                self.audioPlayer.play()
            }
            DispatchQueue.main.async {
                self.isRunning = true
                self.status = self.audioEnabled ? "Live • capture-card audio only" : "Live • audio off"
            }
        }
    }

    func stop() {
        log("capture.stop", "requested")
        if isRecording { finishRecording() }
        if usesDirectUVC {
            wantsCapture = false
            suspendCapture()
            status = "已停止"
            return
        }
        queue.async {
            self.session.stopRunning()
            self.audioPlayer.stop()
            self.audioEngine.stop()
            DispatchQueue.main.async {
                self.isRunning = false
                self.status = "Stopped"
            }
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        log("audio.toggle", "enabled=\(enabled)")
        audioEnabled = enabled
        guard isRunning else { return }
        if enabled {
            do {
                if usesDirectUVC { try captureCardAudio.start() }
                else {
                    try AVAudioSession.sharedInstance().setActive(true)
                    try audioEngine.start()
                    audioPlayer.play()
                }
                status = "Live • capture-card audio only"
            } catch {
                log("ERROR.audio.toggle", error.localizedDescription)
                audioEnabled = false
                status = "USB video live • capture-card audio unavailable"
            }
        } else {
            if usesDirectUVC {
                captureCardAudio.stop()
            } else {
                audioPlayer.stop()
                audioEngine.stop()
            }
            status = "Live • audio off"
        }
    }

    func toggleRecording() {
        log("recording.toggle", "isRecording=\(isRecording)")
        if isRecording {
            finishRecording()
            return
        }
        guard currentFrameWidth > 0, currentFrameHeight > 0 else {
            lastAction = "等待第一帧后才能录制"
            return
        }
        do {
            try recorder.start(width: currentFrameWidth, height: currentFrameHeight,
                               fps: activeFPS)
            isRecording = true
            lastAction = "录制中"
        } catch {
            lastAction = "录制启动失败"
        }
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        recorder.finish { [weak self] url in
            self?.lastAction = url == nil ? "录制失败" : "录制已保存到照片"
        }
    }

    func takeScreenshot() {
        log("screenshot", "requested")
        guard let directImage else {
            lastAction = "暂无画面可截图"
            return
        }
        let image = UIImage(cgImage: directImage)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] permission in
            guard permission == .authorized || permission == .limited else {
                DispatchQueue.main.async { self?.lastAction = "照片权限未开启" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { _, error in
                DispatchQueue.main.async {
                    self?.lastAction = error == nil ? "截图已保存到照片" : "截图保存失败"
                }
            }
        }
    }

    func applyFormat(to device: AVCaptureDevice) {
        guard selectedResolution != "Auto" || selectedFrameRate != "Auto" else { return }
        let width = selectedResolution == "1920 × 1080" ? 1920 : selectedResolution == "1280 × 720" ? 1280 : 720
        let height = selectedResolution == "1920 × 1080" ? 1080 : selectedResolution == "1280 × 720" ? 720 : 480
        let fps = selectedFrameRate == "60 fps" ? 60.0 : selectedFrameRate == "30 fps" ? 30.0 : 24.0
        guard let format = device.formats.first(where: { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == width && d.height == height && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= fps }
        }) else { return }
        try? device.lockForConfiguration()
        device.activeFormat = format
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.unlockForConfiguration()
    }
}

extension CaptureSessionManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === audioOutput,
              let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleBuffer.numSamples)) else { return }
        pcm.frameLength = AVAudioFrameCount(sampleBuffer.numSamples)
        var size = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, bufferListSizeNeededOut: &size, bufferListOut: list, bufferListSize: size, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr else { return }
        let source = UnsafeMutableAudioBufferListPointer(list)
        let destination = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for index in 0..<min(source.count, destination.count) {
            guard let sourceData = source[index].mData, let destinationData = destination[index].mData else { continue }
            memcpy(destinationData, sourceData, min(Int(source[index].mDataByteSize), Int(destination[index].mDataByteSize)))
        }
        audioPlayer.scheduleBuffer(pcm)
    }
}

extension CaptureSessionManager: MNDirectUVCBackendDelegate {
    func uvcBackendDidDiscoverModesJSON(_ json: String, deviceName name: String) {
        guard let data = json.data(using: .utf8), let found = try? JSONDecoder().decode([UVCMode].self, from: data) else { return }
        modes = found.sorted { a, b in
            if a.width * a.height != b.width * b.height { return a.width * a.height > b.width * b.height }
            if a.fps != b.fps { return a.fps > b.fps }
            return a.encoding < b.encoding
        }
        deviceName = name
        if !captureBusy { status = found.isEmpty ? "采集卡未提供可用的 MJPEG/YUYV/UYVY/RGB 模式" : "已找到 \(found.count) 个采集模式" }
    }

    func uvcBackendDidSelectModeID(_ modeID: String) {
        activeMode = modes.first(where: { $0.id == modeID })?.title ?? modeID
    }

    func uvcBackendDidStart(withWidth width: UInt, height: UInt, fps: UInt) {
        guard wantsCapture else { directBackend.stop(); return }
        isOpening = false
        isRunning = true
        beganAt = CACurrentMediaTime()
        activeFPS = Int32(max(1, fps))
        if activeMode.isEmpty { activeMode = "\(width) × \(height) · \(fps) fps" }
        UIApplication.shared.isIdleTimerDisabled = true
        status = lastFrameAt > 0 ? "正在采集 · \(activeMode)" : "USB 已打开，等待第一帧…"
        log("uvc.ready", activeMode)
        // Audio failure must never prevent USB video from starting.
        if audioEnabled {
            do { try captureCardAudio.start() }
            catch { log("ERROR.audio", error.localizedDescription) }
        }
    }

    func uvcBackendDidReceiveRGB(_ rgb: Data, width: UInt, height: UInt) {
        // Called on the bounded serial frame queue, not the UI thread.
        let sourceWidth = Int(width), sourceHeight = Int(height)
        guard sourceWidth > 0, sourceHeight > 0, sourceWidth <= 4096, sourceHeight <= 2160,
              rgb.count >= sourceWidth * sourceHeight * 3 else { return }
        let snapshot: (UInt, Int, Bool) = DispatchQueue.main.sync {
            (sessionEpoch, resolutionScale, wantsCapture)
        }
        guard snapshot.2, let provider = CGDataProvider(data: rgb as CFData),
              let image = CGImage(width: sourceWidth, height: sourceHeight, bitsPerComponent: 8,
                bitsPerPixel: 24, bytesPerRow: sourceWidth * 3, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        let scale = CGFloat(max(25, min(100, snapshot.1))) / 100
        var previewImage = image
        if scale < 1 {
            let scaled = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            if let result = imageContext.createCGImage(scaled, from: scaled.extent.integral) { previewImage = result }
        }
        // Synchronous publication bounds both processing and display to one pending frame.
        DispatchQueue.main.sync {
            guard wantsCapture, sessionEpoch == snapshot.0, isRunning || isOpening else { return }
            if lastFrameAt == 0 { status = "正在采集 · \(activeMode)" }
            lastFrameAt = CACurrentMediaTime()
            frameCount += 1
            currentFrameWidth = sourceWidth
            currentFrameHeight = sourceHeight
            directImage = image
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            directPreviewLayer.contents = previewImage
            CATransaction.commit()
            // Keep recording dimensions independent of preview scale.
            if isRecording { recorder.append(rgb: rgb, width: sourceWidth, height: sourceHeight) }
        }
    }

    func uvcBackendDidFail(_ message: String) {
        if wantsCapture { recoverCapture(message) }
        else {
            modes = []
            deviceName = "未连接采集卡"
            status = message
            log("ERROR.uvc", message)
        }
    }
}
