import SwiftUI
import ApplicationServices
import UniformTypeIdentifiers

struct RecordView: View {
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var session: SessionController

    @AppStorage("countdown") private var countdown = 3
    @AppStorage("targetMinutes") private var targetMinutes = 0.0
    @AppStorage("captureKeys") private var captureKeys = false
    @AppStorage("hideNotifications") private var hideNotifications = true
    @AppStorage("hideDesktopIcons") private var hideDesktopIcons = false
    @AppStorage("includePopups") private var includePopups = true
    @AppStorage("playAudio") private var playAudio = false
    @AppStorage("playAudioPath") private var playAudioPath = ""
    @ViewState private var keysTrusted = AXIsProcessTrusted()

    @ViewState private var selectedID: String?
    /// Video format each window was last sized for (source id → format id).
    @ViewState private var appliedFormats: [String: String] = [:]
    @ViewState private var cardsHeight: CGFloat = 230

    private var selected: CaptureSource? { sources.source(id: selectedID) }

    var body: some View {
        HStack(spacing: 0) {
            SourceSidebar(selectedID: $selectedID)
                .frame(width: 264)
                .background(Theme.panel)
            Rectangle().fill(Theme.stroke).frame(width: 1)
            VStack(spacing: 0) {
                // The preview fills whatever height the panels leave; below a usable size, scroll.
                GeometryReader { geo in
                    ScrollView(.vertical) {
                        VStack(spacing: 16) {
                            PreviewStage(source: selected)
                                .frame(height: max(220, geo.size.height - 40 - 16 - cardsHeight))
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .top, spacing: 16) { cards(sideBySide: true) }
                                VStack(spacing: 16) { cards(sideBySide: false) }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardsHeight = $0 }
                        }
                        .padding(20)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                bottomBar
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .background(Theme.window)
        }
        // Pin to the leading edge so over-wide content can never push the sidebar off-screen.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .task {
            await sources.refresh()
            // `--select-window`: preselect the first window (handy for testing layouts).
            if CommandLine.arguments.contains("--select-window") { selectedID = sources.windows.first?.id }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await sources.refresh() }
        }
    }

    /// The window-size card (windows only, at its natural width) and the options, which take
    /// the rest of the row and lay their tiles out in as many columns as fit.
    @ViewBuilder
    private func cards(sideBySide: Bool) -> some View {
        if let src = selected, src.kind == .window {
            WindowSizeCard(source: src, appliedFormat: Binding(
                get: { appliedFormats[src.id] },
                set: { appliedFormats[src.id] = $0 }))
                .frame(width: sideBySide ? 420 : nil)
        }
        recordingCard
            .frame(minWidth: sideBySide ? 250 : nil, maxWidth: .infinity)
    }

    private var recordingCard: some View {
        Card(title: "Recording") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 10, alignment: .top)],
                      alignment: .leading, spacing: 10) {
                RecordOption("Countdown", caption: "Seconds to get ready after you press Record.") {
                    Picker("", selection: $countdown) {
                        Text("Off").tag(0)
                        Text("3 s").tag(3)
                        Text("5 s").tag(5)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                RecordOption("Target length", caption: "The timer turns red past this. 0 = none.") {
                    HStack(spacing: 5) {
                        TextField("", value: $targetMinutes, format: .number.precision(.fractionLength(0...1)))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 44)
                        Text("min").font(.system(size: 11.5)).foregroundStyle(Theme.dim)
                    }
                }
                RecordOption("Keyboard", caption: captureKeys && !keysTrusted ? nil
                           : "Shows shortcuts on screen; auto-zoom follows typing. Typing is never saved.") {
                    Toggle("", isOn: Binding(get: { captureKeys }, set: { on in
                        captureKeys = on
                        if on && !AXIsProcessTrusted() { Permissions.requestAccessibility() }
                        keysTrusted = AXIsProcessTrusted()
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                } detail: {
                    if captureKeys && !keysTrusted {
                        HStack(spacing: 6) {
                            Text("Needs Accessibility access.").font(.system(size: 11)).foregroundStyle(Theme.record)
                            Button("Open Settings") { Permissions.openAccessibilitySettings() }
                                .buttonStyle(.link).font(.system(size: 11))
                        }
                    }
                }
                RecordOption("Play audio", caption: playAudio ? nil
                           : "Plays a track from the moment recording starts, to time your actions to. Not recorded.") {
                    Toggle("", isOn: Binding(get: { playAudio }, set: { on in
                        playAudio = on
                        if on && playAudioPath.isEmpty { chooseAudio() }
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                } detail: {
                    if playAudio {
                        HStack(spacing: 6) {
                            Image(systemName: "music.note").font(.system(size: 11)).foregroundStyle(Theme.dim)
                            Text(audioMissing ? "No track chosen" : URL(fileURLWithPath: playAudioPath).lastPathComponent)
                                .font(.system(size: 11.5))
                                .foregroundStyle(audioMissing ? Theme.record : Theme.text)
                                .lineLimit(1).truncationMode(.middle)
                                .help(playAudioPath)
                            Spacer(minLength: 4)
                            Button("Choose…") { chooseAudio() }
                                .buttonStyle(.link).font(.system(size: 11))
                        }
                    }
                }
                if selected?.kind == .window {
                    RecordOption("Include popups", caption: "Also records the app’s dialogs, menus and other windows that open over this one.") {
                        Toggle("", isOn: $includePopups)
                            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    }
                }
                if selected?.kind != .window {
                    RecordOption("Clean desktop", caption: "Left out of the recording.") {
                        EmptyView()
                    } detail: {
                        VStack(alignment: .leading, spacing: 5) {
                            Toggle(isOn: $hideNotifications) {
                                Text("Hide notifications").font(.system(size: 12)).foregroundStyle(Theme.text)
                            }
                            Toggle(isOn: $hideDesktopIcons) {
                                Text("Hide desktop icons").font(.system(size: 12)).foregroundStyle(Theme.text)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            keysTrusted = AXIsProcessTrusted()
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            if let err = session.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.record)
                    .lineLimit(2)
            } else {
                Text("⇧⌘R to record · ⇧⌘S for a screenshot · ⌥⌘S to stop")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.faint)
            }
            Spacer()
            Button {
                screenshot()
            } label: {
                Label("Screenshot", systemImage: "camera.viewfinder")
            }
            .buttonStyle(ScreenshotButtonStyle())
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .help("Capture a still right now and open it in the editor to add a background")
            .disabled(selected == nil || session.phase != .idle)
            .opacity(selected == nil || session.phase != .idle ? 0.4 : 1)
            Button {
                begin()
            } label: {
                HStack(spacing: 8) {
                    Circle().fill(.white).frame(width: 9, height: 9)
                    Text("Record")
                }
            }
            .buttonStyle(RecordButtonStyle())
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(selected == nil || session.phase != .idle)
            .opacity(selected == nil || session.phase != .idle ? 0.4 : 1)
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private var audioMissing: Bool {
        playAudioPath.isEmpty || !FileManager.default.fileExists(atPath: playAudioPath)
    }

    private func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a track to play while you record"
        if !playAudioPath.isEmpty { panel.directoryURL = URL(fileURLWithPath: playAudioPath).deletingLastPathComponent() }
        if panel.runModal() == .OK, let url = panel.url {
            playAudioPath = url.path
        } else if audioMissing {
            playAudio = false
        }
    }

    private func begin() {
        guard let src = selected else { return }
        session.start(source: src, options: options(for: src))
    }

    private func screenshot() {
        guard let src = selected else { return }
        session.screenshot(source: src, options: options(for: src))
    }

    private func options(for src: CaptureSource) -> SessionOptions {
        SessionOptions(countdown: countdown, targetMinutes: targetMinutes,
                                  format: VideoFormat.find(appliedFormats[src.id]),
                                  captureKeys: captureKeys, hideNotifications: hideNotifications,
                                  hideDesktopIcons: hideDesktopIcons, includePopups: includePopups,
                                  playAudio: playAudio && !audioMissing ? URL(fileURLWithPath: playAudioPath) : nil)
    }
}

/// One recording option: its name with the control on the right, then any detail and a short caption.
private struct RecordOption<Control: View, Detail: View>: View {
    let title: String
    let caption: String?
    @ViewBuilder var control: Control
    @ViewBuilder var detail: Detail

    init(_ title: String, caption: String? = nil, @ViewBuilder control: () -> Control,
         @ViewBuilder detail: () -> Detail = { EmptyView() }) {
        self.title = title
        self.caption = caption
        self.control = control()
        self.detail = detail()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                    .lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                control
            }
            .frame(minHeight: 20)
            detail
            if let caption {
                Text(caption).font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Theme.raised.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.stroke.opacity(0.7)))
    }
}

// MARK: - Sidebar

private struct SourceSidebar: View {
    @EnvironmentObject private var sources: SourceStore
    @Binding var selectedID: String?

    var body: some View {
        VStack(spacing: 0) {
            if let err = sources.error {
                VStack(alignment: .leading, spacing: 10) {
                    Text(err).font(.system(size: 12)).foregroundStyle(Theme.dim)
                    Button("Open Privacy Settings") { Permissions.openScreenRecordingSettings() }
                        .buttonStyle(ChipStyle())
                }
                .padding(14)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        group("Displays", sources.displays)
                        group("Windows", sources.windows)
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }

            HStack {
                Text("\(sources.displays.count) display\(sources.displays.count == 1 ? "" : "s") · \(sources.windows.count) window\(sources.windows.count == 1 ? "" : "s")")
                    .font(.system(size: 11)).foregroundStyle(Theme.faint)
                Spacer()
                Button { Task { await sources.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconButtonStyle(size: 24))
                    .help("Refresh")
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ items: [CaptureSource]) -> some View {
        if !items.isEmpty {
            SectionHeader(title: title)
                .padding(.horizontal, 8)
                .padding(.top, 14)
                .padding(.bottom, 4)
            ForEach(items) { src in
                SourceRow(source: src, selected: src.id == selectedID)
                    .onTapGesture { selectedID = src.id }
            }
        }
    }
}

private struct SourceRow: View {
    let source: CaptureSource
    let selected: Bool
    @ViewState private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            if let icon = source.icon {
                Image(nsImage: icon).resizable().frame(width: 24, height: 24)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(source.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text(source.kind == .window ? "\(source.appName) · \(source.sizeLabel)" : source.sizeLabel)
                    .font(.system(size: 10.5))
                    .foregroundStyle(selected ? Color.white.opacity(0.7) : Theme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? Color.accentColor.opacity(0.55) : hovering ? Theme.raised : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Preview

private struct PreviewStage: View {
    let source: CaptureSource?
    @EnvironmentObject private var sources: SourceStore
    @ViewState private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Theme.canvas)
            if let source {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
                        .padding(EdgeInsets(top: 24, leading: 28, bottom: 60, trailing: 28))
                } else {
                    ProgressView().controlSize(.small)
                }
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        if let icon = source.icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                        Text(source.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text(source.kind == .window ? "\(source.appName) · \(source.sizeLabel)" : source.sizeLabel)
                            .font(.system(size: 11)).foregroundStyle(Theme.dim).lineLimit(1)
                        Spacer()
                        Text("LIVE")
                            .font(.system(size: 9, weight: .bold)).tracking(0.8)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(Theme.dim)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.panel.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                    .padding(10)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "macwindow.on.rectangle").font(.system(size: 30, weight: .light))
                    Text("Select a window or display").font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Theme.faint)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
        .task(id: source?.id) {
            image = nil
            guard let id = source?.id else { return }
            while !Task.isCancelled {
                if let img = await sources.thumbnail(for: id) { image = img }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
}

// MARK: - Window size (video-format presets)

private struct WindowSizeCard: View {
    let source: CaptureSource
    @Binding var appliedFormat: String?
    @EnvironmentObject private var sources: SourceStore
    @AppStorage("centerOnResize") private var center = true
    @ViewState private var width = 1280.0
    @ViewState private var height = 720.0
    @ViewState private var status: String?
    @ViewState private var isError = false

    var body: some View {
        Card(title: "Window Size") {
            Text("Sizes the window for your target video, leaving room for the background around it.")
                .font(.system(size: 11)).foregroundStyle(Theme.faint)

            HStack(spacing: 8) {
                ForEach(VideoFormat.all) { format in
                    let rec = WindowResizer.recommendedSize(for: format, source: source)
                    Button {
                        apply(rec.size, format: format, fitted: rec.fitted)
                    } label: {
                        VStack(spacing: 3) {
                            FormatGlyph(aspect: format.aspect)
                            Text(format.name).font(.system(size: 12, weight: .semibold))
                            Text(format.pixelLabel).font(.system(size: 9.5).monospacedDigit()).opacity(0.6)
                        }
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(FormatButtonStyle(selected: appliedFormat == format.id))
                    .help("\(format.platform) \(format.name) (\(format.pixelLabel)) → window \(Int(rec.size.width)) × \(Int(rec.size.height)) pt\(rec.fitted ? ", scaled to fit your screen" : "")")
                }
            }

            HStack(spacing: 8) {
                Text("Custom").font(.system(size: 12)).foregroundStyle(Theme.dim).fixedSize()
                    .frame(width: 48, alignment: .leading)
                TextField("W", value: $width, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 56)
                Text("×").foregroundStyle(Theme.faint)
                TextField("H", value: $height, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 56)
                Text("pt").font(.system(size: 12)).foregroundStyle(Theme.faint)
                Button("Apply") { apply(CGSize(width: width, height: height), format: nil, fitted: false) }
                    .buttonStyle(ChipStyle()).fixedSize()
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Toggle(isOn: $center) {
                    Text("Center on screen").font(.system(size: 12)).foregroundStyle(Theme.dim)
                }
                .toggleStyle(.checkbox)
                .fixedSize()
                Spacer(minLength: 0)
                Button("Bring to Front") { WindowResizer.bringToFront(source) }
                    .buttonStyle(ChipStyle()).fixedSize()
            }

            Text(status ?? "Current size \(Int(source.frame.width)) × \(Int(source.frame.height)) pt.")
                .font(.system(size: 11))
                .foregroundStyle(isError ? Theme.record : Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: syncFields)
        .onChange(of: source.id) {
            syncFields()
            status = nil
        }
    }

    private func syncFields() {
        width = source.frame.width.rounded()
        height = source.frame.height.rounded()
    }

    private func apply(_ size: CGSize, format: VideoFormat?, fitted: Bool) {
        do {
            let f = try WindowResizer.resize(source, to: size, center: center)
            width = f.width.rounded()
            height = f.height.rounded()
            appliedFormat = format?.id
            if let format {
                status = "Sized for \(format.platform) \(format.name): \(Int(f.width)) × \(Int(f.height)) pt"
                    + (fitted ? " (scaled to fit your screen)." : ".")
                    + " The editor will open set to \(format.pixelLabel)."
            } else {
                status = "Resized to \(Int(f.width)) × \(Int(f.height)) pt."
            }
            isError = false
        } catch {
            status = error.localizedDescription
            isError = true
        }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            await sources.refresh()
        }
    }
}

/// Tiny frame showing the format's shape.
private struct FormatGlyph: View {
    let aspect: AspectPreset

    private var size: CGSize {
        switch aspect {
        case .vertical: CGSize(width: 10, height: 18)
        case .square: CGSize(width: 15, height: 15)
        case .standard: CGSize(width: 20, height: 15)
        default: CGSize(width: 24, height: 13.5)
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .strokeBorder(lineWidth: 1.3)
            .frame(width: size.width, height: size.height)
            .frame(height: 20)
            .opacity(0.8)
    }
}

private struct FormatButtonStyle: ButtonStyle {
    var selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? Color.white : Theme.text)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.accentColor.opacity(0.55) : configuration.isPressed ? Theme.hover : Theme.raised)
            )
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.accentColor : Theme.stroke, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
    }
}

/// Secondary capsule beside Record.
private struct ScreenshotButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background(Capsule().fill(configuration.isPressed ? Theme.hover : Theme.raised))
            .overlay(Capsule().strokeBorder(Theme.stroke))
    }
}

enum Permissions {
    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}
