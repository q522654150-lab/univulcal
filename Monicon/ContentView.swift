import SwiftUI
import AVFoundation

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

struct ContentView: View {
    @EnvironmentObject private var capture: CaptureSessionManager
    @State private var showSettings = false
    @State private var isFullscreen = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                if !isFullscreen {
                    HStack {
                        Label(L("app.name"), systemImage: "gamecontroller.fill")
                            .font(.headline.weight(.bold))
                        Spacer()
                        Circle().fill(capture.isRunning ? .green : .gray).frame(width: 8, height: 8)
                        Text(capture.isRunning ? L("status.live") : L("status.idle"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Button { showSettings = true } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding()
                }

                GeometryReader { _ in
                    ZStack {
                        RoundedRectangle(cornerRadius: isFullscreen ? 0 : 18)
                            .fill(Color(red: 0.06, green: 0.07, blue: 0.09))

                        if capture.usesDirectUVC && capture.isRunning {
                            DirectImagePreview(layer: capture.directPreviewLayer, mode: capture.displayMode)
                                .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 14))
                                .padding(isFullscreen ? 0 : 10)
                        } else if capture.isRunning {
                            VideoPreview(session: capture.session, mode: capture.displayMode)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 14))
                                .padding(isFullscreen ? 0 : 10)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "rectangle.inset.filled.and.person.filled")
                                    .font(.system(size: 42))
                                    .foregroundStyle(.secondary)
                                Text(L("screen.placeholder.title"))
                                    .font(.title3.weight(.semibold))
                                Text(L("screen.placeholder.subtitle"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .padding()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            isFullscreen.toggle()
                        }
                    )
                }

                if !isFullscreen {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(capture.status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if capture.isRunning {
                                Text("显示 \(capture.actualFPS) FPS").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            if !capture.lastAction.isEmpty {
                                Text(capture.lastAction)
                                    .font(.caption)
                                    .foregroundStyle(capture.isRecording ? .red : .secondary)
                            }
                        }
                        Spacer()
                        CaptureActionButton(isRecording: capture.isRecording,
                                            onSingleTap: { capture.takeScreenshot() },
                                            onDoubleTap: { capture.toggleRecording() })
                            .frame(width: 58, height: 44)
                        Button(capture.captureBusy ? L("button.stop") : L("button.start")) {
                            capture.captureBusy ? capture.stop() : capture.start()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(capture) }
        .onAppear { capture.refreshDevices() }
    }
}

struct DirectImagePreview: UIViewRepresentable {
    let layer: CALayer
    let mode: VideoDisplayMode
    func makeUIView(context: Context) -> DirectPreviewView { DirectPreviewView(content: layer) }
    func updateUIView(_ view: DirectPreviewView, context: Context) {
        layer.contentsGravity = mode == .fit ? .resizeAspect : mode == .fill ? .resizeAspectFill : .resize
    }
}

final class DirectPreviewView: UIView {
    private let content: CALayer
    init(content: CALayer) {
        self.content = content
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        content.removeFromSuperlayer()
        layer.addSublayer(content)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        CATransaction.commit()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct CaptureActionButton: View {
    let isRecording: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    @State private var pendingSingleTap: DispatchWorkItem?

    var body: some View {
        Image(systemName: isRecording ? "stop.circle.fill" : "record.circle")
            .font(.system(size: 28))
            .foregroundStyle(isRecording ? .red : .white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                pendingSingleTap?.cancel()
                onDoubleTap()
            }
            .onTapGesture(count: 1) {
                let work = DispatchWorkItem { onSingleTap() }
                pendingSingleTap = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
            }
            .accessibilityLabel(L(isRecording ? "record.stop.accessibility" : "record.accessibility"))
            .accessibilityHint(L("record.hint"))
    }
}

struct SettingsView: View {
    @EnvironmentObject private var capture: CaptureSessionManager

    var body: some View {
        NavigationView {
            Form {
                Section("采集卡与输入模式") {
                    Text(capture.deviceName)
                    Button("刷新采集卡模式") { capture.refreshDevices() }
                        .disabled(capture.captureBusy)
                    Picker("自动模式策略", selection: $capture.capturePolicy) {
                        Text("流畅优先").tag("smooth")
                        Text("清晰优先").tag("quality")
                        Text("兼容优先").tag("compatibility")
                    }
                    .disabled(capture.captureBusy)
                    Picker("传输格式", selection: $capture.selectedEncoding) {
                        Text("自动").tag("Auto")
                        Text("MJPEG").tag("MJPEG")
                        Text("YUYV").tag("YUYV")
                        Text("UYVY").tag("UYVY")
                        Text("RGB").tag("RGB")
                    }
                    .disabled(capture.captureBusy)
                    .onChange(of: capture.selectedEncoding) { _ in capture.selectedModeID = "" }
                    Picker("采集分辨率与帧率", selection: $capture.selectedModeID) {
                        Text("自动选择").tag("")
                        ForEach(capture.modes.filter { capture.selectedEncoding == "Auto" || $0.encoding == capture.selectedEncoding }) { mode in
                            Text(mode.title).tag(mode.id)
                        }
                    }
                    .disabled(capture.captureBusy)
                    Text("模式由采集卡实际提供。更改输入模式前请先停止采集；自动模式启动失败时会尝试其他可用模式。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !capture.activeMode.isEmpty { Text("上次协商：\(capture.activeMode)").font(.caption) }
                }
                Section("预览画面") {
                    Picker("预览分辨率比例", selection: $capture.resolutionScale) {
                        ForEach(capture.resolutionScales, id: \.self) { value in Text("\(value)%").tag(value) }
                    }
                    Text("仅调整预览清晰度，不改变 USB 输入模式；截图和录像保留输入分辨率。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(L("settings.audio")) {
                    Toggle(isOn: Binding(
                        get: { capture.audioEnabled },
                        set: { capture.setAudioEnabled($0) }
                    )) {
                        Label(L("settings.audio"), systemImage: "speaker.wave.2.fill")
                    }
                    Text(L("settings.audio.help")).font(.caption).foregroundStyle(.secondary)
                }
                Section(L("settings.log")) {
                    Toggle(isOn: Binding(
                        get: { capture.logMode },
                        set: { capture.setLogMode($0) }
                    )) {
                        Label(L("settings.log"), systemImage: "waveform.path.ecg")
                    }
                    Text(L("settings.log.help")).font(.caption).foregroundStyle(.secondary)
                }
                Section(L("settings.video")) {
                    Picker(L("settings.video.mode"), selection: $capture.displayMode) {
                        ForEach(VideoDisplayMode.allCases) { mode in
                            Text(mode.localizedTitle).tag(mode)
                        }
                    }
                    Text(L("settings.video.help")).font(.caption).foregroundStyle(.secondary)
                }
                Section(L("settings.links")) {
                    Link(L("link.issue"), destination: URL(string: "https://github.com/twoyears666/monicon/issues/new")!)
                    Link(L("link.repository"), destination: URL(string: "https://github.com/twoyears666/monicon")!)
                }
            }
            .navigationTitle(L("settings.title"))
        }
        .navigationViewStyle(.stack)
    }
}

struct VideoPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let mode: VideoDisplayMode

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.set(mode: mode)
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.videoPreviewLayer.session = session
        uiView.set(mode: mode)
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        videoPreviewLayer.videoGravity = .resizeAspect
        backgroundColor = .black
    }
    func set(mode: VideoDisplayMode) {
        switch mode {
        case .fit: videoPreviewLayer.videoGravity = .resizeAspect
        case .stretch: videoPreviewLayer.videoGravity = .resize
        case .fill: videoPreviewLayer.videoGravity = .resizeAspectFill
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
