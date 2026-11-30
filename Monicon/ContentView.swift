import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import PhotosUI

private struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}
struct ContentView: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @EnvironmentObject private var preferences: ViewerPreferences
    @State private var showSettings = false
    @State private var showDiagnostics = false
    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var fullscreen = false
    @State private var shareItem: ShareItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                if !fullscreen { header }
                ZStack {
                    if capture.frameSize.width > 0 {
                        InteractivePreview(content: capture.directPreviewLayer, sourceSize: capture.frameSize,
                            configuration: preferences.value, onInteraction: saveInteraction,
                            onDoubleTap: { fullscreen.toggle() })
                    } else { placeholder }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                if !fullscreen { footer }
            }
            if fullscreen {
                VStack { HStack { Spacer()
                    Button { fullscreen = false } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").padding(12) }
                        .background(.ultraThinMaterial, in: Circle()).padding()
                        .accessibilityLabel("退出全屏")
                }; Spacer() }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(capture).environmentObject(preferences) }
        .sheet(isPresented: $showDiagnostics) { DiagnosticsView().environmentObject(capture) }
        .sheet(isPresented: $showFiles) { FileMediaPicker { capture.importMedia($0) } }
        .sheet(isPresented: $showPhotos) { PhotoMediaPicker(onSelect: capture.importMedia, onError: { capture.lastAction = $0 }) }
        .sheet(item: $shareItem) { ShareSheet(items: [$0.url]) }
        .onAppear { capture.refreshDevices() }
    }
    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "display").foregroundColor(.cyan)
            Picker("输入源", selection: Binding(get: { capture.inputSource }, set: { capture.selectInput($0) })) {
                ForEach(InputSource.allCases) { source in Text(source.title).tag(source) }
            }.pickerStyle(.menu).disabled(capture.isImporting)
            importMenu
            Spacer(minLength: 4)
            Button { showDiagnostics = true } label: { Image(systemName: "waveform.path.ecg") }.accessibilityLabel("诊断")
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("设置")
            Button { fullscreen = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.accessibilityLabel("全屏")
        }.padding()
    }
    private var importMenu: some View {
        Menu {
            Button("从文件导入图片或视频") { showFiles = true }
            Button("从照片选择") { showPhotos = true }
        } label: { Label(capture.isImporting ? "导入中…" : "导入", systemImage: "square.and.arrow.down") }
        .disabled(capture.isImporting)
    }
    private var placeholder: some View {
        VStack(spacing: 18) {
            Image(systemName: "display").font(.system(size: 48)).foregroundColor(.cyan)
            Text(capture.status).font(.headline).multilineTextAlignment(.center)
            if capture.isOpening || capture.isRecovering { ProgressView() }
            HStack {
                Button("运行动态测试图") { capture.selectInput(.test); capture.start() }.buttonStyle(.borderedProminent)
                importMenu.buttonStyle(.bordered)
            }
            Text("无需采集卡也可测试画面、缩放、截图和录像")
                .font(.footnote).foregroundColor(.secondary)
        }.padding(24)
    }
    private var footer: some View {
        VStack(spacing: 10) {
            HStack {
                Text(capture.status).font(.caption).lineLimit(2)
                Spacer()
                Text("\(capture.actualFPS) FPS").font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    Button(capture.captureBusy ? "停止" : "开始") { capture.captureBusy ? capture.stop() : capture.start() }
                        .buttonStyle(.borderedProminent).disabled(capture.isImporting)
                    Button { capture.takeScreenshot() } label: { Label("截图", systemImage: "camera") }
                    Button { capture.toggleRecording() } label: {
                        Label(capture.isRecording ? "结束录像" : "录像", systemImage: capture.isRecording ? "stop.circle.fill" : "record.circle")
                    }.foregroundColor(capture.isRecording ? .red : .primary)
                        .disabled(capture.isFinishingRecording)
                    Button("复位画面") { preferences.resetView() }
                    Button("1:1") { preferences.value.displayMode = .pixelPerfect; preferences.resetView() }
                    Button { preferences.value.rotation = (preferences.value.rotation + 1) % 4; preferences.resetView() } label: {
                        Image(systemName: "rotate.right")
                    }.accessibilityLabel("画面旋转 90 度")
                    if let url = capture.lastRecordingURL {
                        Button("分享录像") { shareItem = ShareItem(url: url) }
                    }
                }
            }
            if !capture.lastAction.isEmpty {
                Text(capture.lastAction).font(.caption).foregroundColor(capture.isRecording ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding()
    }
    private func saveInteraction(_ zoom: CGFloat, _ pan: CGPoint) {
        var value = preferences.value
        value.zoom = Double(zoom); value.panX = Double(pan.x); value.panY = Double(pan.y)
        preferences.value = value
    }
}

struct InteractivePreview: UIViewRepresentable {
    let content: CALayer
    let sourceSize: CGSize
    let configuration: ViewerConfiguration
    let onInteraction: (CGFloat, CGPoint) -> Void
    let onDoubleTap: () -> Void
    func makeUIView(context: Context) -> InteractivePreviewView { InteractivePreviewView(content: content) }
    func updateUIView(_ view: InteractivePreviewView, context: Context) {
        view.onInteraction = onInteraction; view.onDoubleTap = onDoubleTap
        view.apply(source: sourceSize, configuration: configuration)
    }
}
final class InteractivePreviewView: UIView, UIGestureRecognizerDelegate {
    private let content: CALayer
    private var source = CGSize(width: 1, height: 1)
    private var config = ViewerConfiguration()
    private var pan = CGPoint.zero
    private var zoom: CGFloat = 1
    private var startPan = CGPoint.zero
    private var startZoom: CGFloat = 1
    private var anchor = CGPoint.zero
    private var interacting = false
    var onInteraction: ((CGFloat, CGPoint) -> Void)?
    var onDoubleTap: (() -> Void)?
    init(content: CALayer) {
        self.content = content
        super.init(frame: .zero)
        backgroundColor = .black; clipsToBounds = true
        content.removeFromSuperlayer(); layer.addSublayer(content)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(pinch); addGestureRecognizer(pan); addGestureRecognizer(double)
        isAccessibilityElement = true; accessibilityLabel = "预览画面，可双指缩放、单指拖动，双击全屏"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func apply(source: CGSize, configuration: ViewerConfiguration) {
        self.source = source; config = configuration
        if !interacting {
            zoom = CGFloat(configuration.zoom)
            pan = CGPoint(x: configuration.panX, y: configuration.panY)
        }
        setNeedsLayout()
    }
    override func layoutSubviews() { super.layoutSubviews(); layoutImage() }
    private func layoutImage() {
        let layout = PreviewGeometry.layout(source: source, viewport: bounds.size, mode: config.displayMode,
            quarterTurns: config.rotation, mirrorX: config.mirrorX, mirrorY: config.mirrorY,
            zoom: zoom, pan: pan, screenScale: window?.screen.scale ?? UIScreen.main.scale)
        pan = layout.clampedPan
        CATransaction.begin(); CATransaction.setDisableActions(true)
        content.bounds = CGRect(origin: .zero, size: source)
        content.position = layout.center
        content.contentsGravity = .resize
        content.magnificationFilter = config.displayMode == .pixelPerfect ? .nearest : .linear
        content.setAffineTransform(layout.transform)
        CATransaction.commit()
    }
    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began {
            interacting = true; startZoom = zoom; startPan = pan
            let point = gesture.location(in: self)
            anchor = CGPoint(x: point.x - bounds.midX, y: point.y - bounds.midY)
        }
        zoom = min(8, max(1, startZoom * gesture.scale))
        pan = PreviewGeometry.anchoredPan(oldPan: startPan, anchorFromCenter: anchor, ratio: zoom / max(1, startZoom))
        let point = gesture.location(in: self)
        pan.x += point.x - bounds.midX - anchor.x
        pan.y += point.y - bounds.midY - anchor.y
        layoutImage()
        if [.ended, .cancelled, .failed].contains(gesture.state) { interacting = false; onInteraction?(zoom, pan) }
    }
    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { interacting = true; startPan = pan }
        let translation = gesture.translation(in: self)
        pan = CGPoint(x: startPan.x + translation.x, y: startPan.y + translation.y)
        layoutImage()
        if [.ended, .cancelled, .failed].contains(gesture.state) { interacting = false; onInteraction?(zoom, pan) }
    }
    @objc private func doubleTapped() { onDoubleTap?() }
}

struct SettingsView: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @EnvironmentObject private var preferences: ViewerPreferences
    @Environment(\.presentationMode) private var presentation
    var body: some View {
        NavigationView {
            Form {
                SourceSettings()
                PreviewSettings()
                Section("其他") {
                    Toggle("声音回放", isOn: Binding(get: { preferences.value.audio }, set: { capture.setAudioEnabled($0) }))
                    Text("当前录像只保存视频，不包含声音。预览旋转、镜像、缩放不改变原始截图和录像。")
                        .font(.caption).foregroundColor(.secondary)
                    Toggle("详细文件日志", isOn: $preferences.value.logMode)
                    Button("恢复默认设置") { capture.stop(); capture.selectedModeID = ""; preferences.restoreDefaults() }
                }
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { presentation.wrappedValue.dismiss() } } }
        }.navigationViewStyle(.stack)
    }
}
private struct SourceSettings: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @EnvironmentObject private var preferences: ViewerPreferences
    var body: some View {
        Group {
            Section("测试图与本地视频") {
                Picker("测试图分辨率", selection: $preferences.value.testWidth) {
                    Text("1280 × 720").tag(1280); Text("1920 × 1080").tag(1920)
                }.disabled(capture.captureBusy)
                Picker("测试图目标帧率", selection: $preferences.value.testFPS) {
                    Text("30 FPS").tag(30); Text("60 FPS").tag(60)
                }.disabled(capture.captureBusy)
                Toggle("本地视频循环播放", isOn: $preferences.value.loopVideo).disabled(capture.captureBusy)
                Text("目标帧率不代表设备实测性能。测试图和本地素材经过共用显示与录制入口。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("USB 采集卡") {
                Text(capture.deviceName)
                Button("刷新采集卡模式") { capture.refreshDevices() }
                    .disabled(capture.captureBusy || capture.inputSource != .usb)
                Picker("自动策略", selection: $preferences.value.policy) {
                    Text("流畅优先").tag("smooth"); Text("清晰优先").tag("quality"); Text("兼容优先").tag("compatibility")
                }.disabled(capture.captureBusy)
                Picker("传输格式", selection: $preferences.value.encoding) {
                    ForEach(["Auto", "MJPEG", "YUYV", "UYVY", "RGB"], id: \.self) { Text($0 == "Auto" ? "自动" : $0).tag($0) }
                }.disabled(capture.captureBusy)
                .onChange(of: preferences.value.encoding) { _ in capture.selectedModeID = "" }
                Picker("采集模式", selection: $capture.selectedModeID) {
                    Text("自动选择").tag("")
                    if !capture.selectedModeID.isEmpty && !capture.modes.contains(where: { $0.id == capture.selectedModeID }) {
                        Text("上次模式（连接后核对）").tag(capture.selectedModeID)
                    }
                    ForEach(capture.modes.filter { preferences.value.encoding == "Auto" || $0.encoding == preferences.value.encoding }) {
                        Text($0.title).tag($0.id)
                    }
                }.disabled(capture.captureBusy)
            }
        }
    }
}
private struct PreviewSettings: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @EnvironmentObject private var preferences: ViewerPreferences
    var body: some View {
        Section("画面与方向") {
            Picker("显示方式", selection: $preferences.value.displayMode) {
                ForEach(VideoDisplayMode.allCases) { Text($0.localizedTitle).tag($0) }
            }.onChange(of: preferences.value.displayMode) { _ in preferences.resetView() }
            Picker("预览分辨率比例", selection: $preferences.value.previewScale) {
                ForEach([25, 50, 75, 100], id: \.self) { Text("\($0)%").tag($0) }
            }.disabled(preferences.value.displayMode == .pixelPerfect)
            Text("1:1 使用原始画面，一枚输入像素对应一枚屏幕像素。双指缩放后可放大；大画面可拖动。")
                .font(.caption).foregroundColor(.secondary)
            Picker("画面旋转", selection: $preferences.value.rotation) {
                ForEach(0..<4) { Text("\($0 * 90)°").tag($0) }
            }.onChange(of: preferences.value.rotation) { _ in preferences.resetView() }
            Toggle("水平镜像", isOn: $preferences.value.mirrorX)
            Toggle("垂直镜像", isOn: $preferences.value.mirrorY)
            Picker("界面方向", selection: $preferences.value.orientation) {
                Text("随设备旋转").tag("auto"); Text("锁定竖屏").tag("portrait"); Text("锁定横屏").tag("landscape")
            }
            Button("复位缩放与位置") { preferences.resetView() }
        }
    }
}
struct DiagnosticsView: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @Environment(\.presentationMode) private var presentation
    @State private var report = ""
    @State private var share: ShareItem?
    var body: some View {
        NavigationView {
            ScrollView { Text(report).font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding()
                .frame(maxWidth: .infinity, alignment: .leading) }
                .navigationTitle("诊断")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { Button("刷新") { report = capture.diagnosticsText() } }
                    ToolbarItem(placement: .navigationBarTrailing) { HStack {
                        Button("导出") { if let url = capture.exportDiagnostics() { share = ShareItem(url: url) } }
                        Button("完成") { presentation.wrappedValue.dismiss() }
                    } }
                }
        }.navigationViewStyle(.stack)
        .onAppear { report = capture.diagnosticsText() }
        .sheet(item: $share) { ShareSheet(items: [$0.url]) }
    }
}
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
struct FileMediaPicker: UIViewControllerRepresentable {
    let onSelect: (URL) -> Void
    @Environment(\.presentationMode) private var presentation
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image, .movie], asCopy: true)
        picker.allowsMultipleSelection = false; picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: FileMediaPicker
        init(_ parent: FileMediaPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.presentation.wrappedValue.dismiss()
            if let url = urls.first { parent.onSelect(url) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.presentation.wrappedValue.dismiss() }
    }
}
struct PhotoMediaPicker: UIViewControllerRepresentable {
    let onSelect: (URL) -> Void
    let onError: (String) -> Void
    @Environment(\.presentationMode) private var presentation
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(); config.selectionLimit = 1; config.filter = .any(of: [.images, .videos])
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config); picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoMediaPicker
        init(_ parent: PhotoMediaPicker) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.presentation.wrappedValue.dismiss()
            guard let provider = results.first?.itemProvider else { return }
            let type = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ? UTType.movie.identifier : UTType.image.identifier
            provider.loadFileRepresentation(forTypeIdentifier: type) { [parent] url, error in
                guard let url = url else {
                    DispatchQueue.main.async { parent.onError(error?.localizedDescription ?? "无法读取照片素材") }; return
                }
                // A provider URL expires on return from this callback: copy it before leaving.
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                do { try FileManager.default.copyItem(at: url, to: copy); DispatchQueue.main.async { parent.onSelect(copy) } }
                catch { DispatchQueue.main.async { parent.onError(error.localizedDescription) } }
            }
        }
    }
}
