import SwiftUI
import AVKit

struct EditorWindow: View {
    @StateObject private var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: SessionController
    @ViewState private var confirmDelete = false

    init(url: URL) {
        _model = StateObject(wrappedValue: EditorModel(url: url))
    }

    var body: some View {
        Group {
            if let error = model.loadError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 30, weight: .light))
                    Text("Can’t open recording").font(.system(size: 14, weight: .semibold))
                    Text(error).font(.system(size: 12)).foregroundStyle(Theme.dim)
                }
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ZStack(alignment: .top) {
                            Theme.canvas
                            if model.isStill {
                                StillView(image: model.stillPreview)
                                    .padding(20)
                            } else {
                                PlayerView(player: model.player)
                                    .overlay {
                                        if model.markingHighlights {
                                            HighlightOverlay(model: model, index: model.highlightAtPlayhead, marking: true)
                                        } else if let i = model.selectedHighlight { HighlightOverlay(model: model, index: i) }
                                        else if model.previewZoomedOut { FocusMarkOverlay(model: model) }
                                    }
                                    .padding(20)
                            }
                            Banner(model: model)
                        }
                        if !model.isStill {
                            TransportBar(model: model)
                            TimelineStrip(model: model)
                                .frame(height: 64 + CGFloat(model.visibleLanes.count) * TimelineStrip.laneStep
                                       + (model.audioWaveform.isEmpty ? 0 : TimelineStrip.audioLaneHeight + 4))
                                .padding(.horizontal, 16)
                                .padding(.bottom, 14)
                                .background(Theme.panel)
                        }
                    }
                    Rectangle().fill(Theme.stroke).frame(width: 1)
                    Inspector(model: model)
                        .frame(width: 304)
                        .background(Theme.panel)
                }
            }
        }
        .background(Theme.window)
        .sheet(isPresented: Binding(get: { model.editingBlur != nil }, set: { if !$0 { model.editingBlur = nil } })) {
            if let i = model.editingBlur { BlurEditor(model: model, index: i) }
        }
        .sheet(isPresented: Binding(get: { model.editingFocus != nil }, set: { if !$0 { model.editingFocus = nil } })) {
            if let i = model.editingFocus { FocusEditor(model: model, index: i) }
        }
        .navigationTitle(model.meta?.sourceName ?? "Editor")
        .navigationSubtitle(model.folder.url.lastPathComponent)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("Reset All Settings") { model.resetAll() }
                        .disabled(model.settings == {
                            var d = model.defaults
                            d.trimStart = model.settings.trimStart
                            d.trimEnd = model.settings.trimEnd
                            return d
                        }())
                    Button("Show in Finder") { model.revealInFinder() }
                    Divider()
                    Button(model.isStill ? "Move Screenshot to Trash…" : "Move Recording to Trash…", role: .destructive) { confirmDelete = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .help("More")

                if let p = model.exportProgress {
                    HStack(spacing: 8) {
                        ProgressView(value: p).progressViewStyle(.linear).frame(width: 120)
                        Text("\(Int(p * 100))%").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim)
                        if !model.isStill {
                            Button { model.cancelExport() } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.dim)
                                .keyboardShortcut(".", modifiers: .command)
                                .help("Cancel the export (⌘.)")
                        }
                    }
                } else if model.isStill {
                    Button { model.copyStill() } label: {
                        Label("Copy", systemImage: "doc.on.doc").labelStyle(.titleAndIcon)
                    }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .help("Copy the image at the Output resolution (⇧⌘C)")
                    .disabled(model.stillPreview == nil)
                    Button { model.exportStill() } label: {
                        Label("Export PNG", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("e", modifiers: .command)
                    .help("Save as PNG at the Output resolution (⌘E)")
                    .disabled(model.stillPreview == nil)
                } else {
                    Menu {
                        ForEach(ExportPreset.allCases) { preset in
                            Button(preset.title) { model.export(preset) }
                            if preset == .current { Divider() }
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                            .labelStyle(.titleAndIcon)
                    } primaryAction: {
                        model.export()
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .help("Export with the Output settings (⌘E), or pick a preset from the arrow")
                    .disabled(model.loadError != nil)
                    // ⌘E still exports directly.
                    Button("") { model.export() }
                        .keyboardShortcut("e", modifiers: .command)
                        .frame(width: 0, height: 0).opacity(0)
                        .disabled(model.loadError != nil)
                }
            }
        }
        .confirmationDialog(model.isStill ? "Move this screenshot to the Trash?" : "Move this recording to the Trash?",
                            isPresented: $confirmDelete) {
            Button("Move to Trash", role: .destructive) {
                model.deleteRecording()
                session.noteLibraryChanged()
                dismiss()
            }
        }
    }
}

/// The edited screenshot, fitted to the canvas.
private struct StillView: View {
    let image: CGImage?

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

/// Over the player while marking or moving focus points (the preview shows the whole
/// recording). Marking: a click sets where the camera looks from the playhead on. A Focus
/// region selected in the timeline: click or drag to move its point. The point is marked
/// with the frame the camera will show around it.
private struct FocusMarkOverlay: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            if let meta = model.meta {
                let out = Layout.outputSize(meta: meta, settings: model.settings)
                let source = meta.contentPixelSize
                // The video is fitted into the view (resizeAspect); the recording sits inside it.
                let k = min(geo.size.width / out.width, geo.size.height / out.height)
                let video = CGRect(x: (geo.size.width - out.width * k) / 2, y: (geo.size.height - out.height * k) / 2,
                                   width: out.width * k, height: out.height * k)
                let cr = FrameRenderer.contentRect(output: out, source: source, padding: model.settings.padding)
                let content = CGRect(x: video.minX + cr.minX * k, y: video.minY + cr.minY * k,
                                     width: cr.width * k, height: cr.height * k)
                let toView: (CGPoint) -> CGPoint = { CGPoint(x: content.minX + $0.x * content.width, y: content.minY + $0.y * content.height) }
                let t = model.currentTime
                let editing = model.markingFocus ? nil : model.selectedFocus
                let active = editing.flatMap { model.settings.focusRegions.indices.contains($0) ? model.settings.focusRegions[$0] : nil }
                    ?? model.settings.focusRegions.first { t >= $0.start && t < $0.end }
                let norm: (CGPoint) -> CGPoint = { CGPoint(x: ($0.x - content.minX) / content.width, y: ($0.y - content.minY) / content.height) }

                ZStack(alignment: .topLeading) {
                    Color.white.opacity(0.001)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { g in
                                // Moving a selected point follows the pointer.
                                if let i = editing { model.setFocusPoint(i, norm(g.location)) }
                            }
                            .onEnded { g in
                                guard editing == nil, content.insetBy(dx: -4, dy: -4).contains(g.location) else { return }
                                model.markFocus(at: norm(g.location))
                            })
                        .onHover { inside in
                            if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                        }

                    if let r = active {
                        let p = CGPoint(x: r.x, y: r.y)
                        let v = FrameRenderer.zoomedView(on: p, level: model.settings.zoomLevel, output: out,
                                                         source: source, padding: model.settings.padding)
                        let o = toView(CGPoint(x: v.x, y: v.y))
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                            .frame(width: v.w * content.width, height: v.h * content.height)
                            .offset(x: o.x, y: o.y)
                            .allowsHitTesting(false)
                        let c = toView(p)
                        ZStack {
                            Circle().fill(Color.accentColor.opacity(0.3))
                            Circle().strokeBorder(Color.white, lineWidth: 2)
                            Circle().fill(Color.white).frame(width: 6, height: 6)
                        }
                        .frame(width: 28, height: 28)
                        .shadow(color: .black.opacity(0.5), radius: 3)
                        .offset(x: c.x - 14, y: c.y - 14)
                        .allowsHitTesting(false)
                    }

                    Text(editing != nil ? "Click or drag to move this Focus point · Esc when done"
                         : "Click where the camera should look · Space plays · F when done")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(.black.opacity(0.65)))
                        .foregroundStyle(.white)
                        .padding(.bottom, 10)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                        .allowsHitTesting(false)
                }
                .clipped()
            }
        }
    }
}

/// Export result / error notice over the canvas.
private struct Banner: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Group {
            if let url = model.exportedURL {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Exported \(url.lastPathComponent)").font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(ChipStyle()).fixedSize()
                }
            } else if let m = model.message {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.record)
                    Text(m).font(.system(size: 12)).lineLimit(2)
                    Button { model.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(IconButtonStyle(size: 20))
                }
            } else if let n = model.notice {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                    Text(n).font(.system(size: 12)).lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background {
            if model.exportedURL != nil || model.message != nil || model.notice != nil {
                RoundedRectangle(cornerRadius: 9).fill(Theme.panel)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.stroke))
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 3)
            }
        }
        .padding(.top, 14)
    }
}

// MARK: - Transport

private struct TransportBar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 4) {
            Text(timecode(model.currentTime))
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text)
                .frame(width: 110, alignment: .leading)

            timelineZoom

            Spacer()

            Button { model.seek(to: model.settings.trimStart) } label: { Image(systemName: "backward.end.fill") }
                .buttonStyle(IconButtonStyle()).help("Go to In point")
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 15))
            }
            .buttonStyle(IconButtonStyle(size: 34))
            .keyboardShortcut(.space, modifiers: [])
            .help("Play / Pause (Space)")
            Button { model.seek(to: model.trimEnd) } label: { Image(systemName: "forward.end.fill") }
                .buttonStyle(IconButtonStyle()).help("Go to Out point")

            Spacer()

            ForEach(model.visibleLanes, id: \.self) { kind in
                if kind == .focus {
                    Button {
                        model.markingFocus.toggle()
                    } label: {
                        Label(model.markingFocus ? "Done Marking" : "Mark Focus", systemImage: "scope").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(ChipStyle(selected: model.markingFocus))
                    .fixedSize()
                    .keyboardShortcut("f", modifiers: [])
                    .help("Mark Focus (F): the player shows the whole recording; play it and click wherever the camera should pan and zoom to")
                } else if kind == .highlight {
                    Button {
                        model.markingHighlights.toggle()
                    } label: {
                        Label(model.markingHighlights ? "Done Marking" : "Mark Highlights", systemImage: "pencil.tip")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(ChipStyle(selected: model.markingHighlights))
                    .fixedSize()
                    .keyboardShortcut("h", modifiers: [])
                    .help("Mark Highlights (H): the player shows the whole recording; drag an oval around anything to circle it at the playhead")
                } else {
                    Button {
                        model.addRegion(kind)
                    } label: {
                        Label(kind.title, systemImage: "plus").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(ChipStyle())
                    .fixedSize()
                    .help(kind.help)
                }
            }
            if !model.visibleLanes.isEmpty { Spacer().frame(width: 10) }

            HStack(spacing: 12) {
                trimField("IN", model.settings.trimStart)
                trimField("OUT", model.trimEnd)
                trimField("DUR", model.trimEnd - model.settings.trimStart)
            }
            Button("I") { model.setIn() }
                .keyboardShortcut("i", modifiers: [])
                .buttonStyle(ChipStyle()).frame(width: 28)
                .help("Set In point at playhead (I)")
            Button("O") { model.setOut() }
                .keyboardShortcut("o", modifiers: [])
                .buttonStyle(ChipStyle()).frame(width: 28)
                .help("Set Out point at playhead (O)")
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    /// Timeline zoom: − / slider / + (⌘- / ⌘= / ⌘0 to fit). Pinching the timeline works too.
    /// Also holds the Delete and Esc shortcuts for the selected region.
    private var timelineZoom: some View {
        let maxZ = model.maxTimelineZoom
        let slider = Binding<Double>(
            get: { maxZ > 1 ? log(model.timelineZoom) / log(maxZ) : 0 },
            set: { model.timelineZoom = min(max(exp($0 * log(maxZ)), 1), maxZ) })
        return HStack(spacing: 2) {
            Button { model.zoomTimeline(by: 1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(IconButtonStyle())
                .keyboardShortcut("-", modifiers: .command)
                .help("Zoom the timeline out (⌘-)")
                .disabled(model.timelineZoom <= 1.001)
            Slider(value: slider, in: 0...1)
                .controlSize(.mini)
                .frame(width: 80)
                .disabled(maxZ <= 1)
                .help("Timeline zoom (pinch the timeline, ⌘= / ⌘-, ⌘0 to fit)")
            Button { model.zoomTimeline(by: 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(IconButtonStyle())
                .keyboardShortcut("=", modifiers: .command)
                .help("Zoom the timeline in (⌘=)")
                .disabled(model.timelineZoom >= maxZ - 0.001)
        }
        .background {
            // Keyboard-only actions.
            Group {
                Button("") { model.timelineZoom = 1 }.keyboardShortcut("0", modifiers: .command)
                Button("") { model.deleteSelected() }.keyboardShortcut(.delete, modifiers: [])
                    .disabled(model.selectedRegion == nil)
                Button("") {
                    if model.markingFocus { model.markingFocus = false }
                    else if model.markingHighlights { model.markingHighlights = false }
                    else { model.selectedRegion = nil }
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .frame(width: 0, height: 0).opacity(0)
        }
    }

    private func trimField(_ label: String, _ t: Double) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.system(size: 8.5, weight: .bold)).tracking(0.6).foregroundStyle(Theme.faint)
            Text(timecode(t)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dim)
        }
    }
}

// MARK: - Timeline

/// Filmstrip with draggable In/Out handles, click markers and a playhead. Click or drag to
/// scrub. Zoomable (pinch, or the transport bar's zoom controls): when zoomed in it scrolls
/// sideways and follows the playhead during playback.
private struct TimelineStrip: View {
    @ObservedObject var model: EditorModel
    static let laneStep: CGFloat = 20
    static let audioLaneHeight: CGFloat = 28
    @ViewState private var scroll = ScrollPosition(x: 0)
    @ViewState private var offset: CGFloat = 0
    @ViewState private var pinchStart: Double?
    /// Where the zoom is anchored: a time and where it sits in the view (x from the left).
    @ViewState private var anchor: (t: Double, x: CGFloat)?

    var body: some View {
        GeometryReader { geo in
            let vw = geo.size.width
            let w = vw * CGFloat(model.timelineZoom)
            let d = max(model.duration, 0.01)
            ScrollView(.horizontal, showsIndicators: model.timelineZoom > 1.001) {
                strip(w: w, vw: vw, fullH: geo.size.height, d: d)
                    .frame(width: w, height: geo.size.height, alignment: .topLeading)
            }
            .scrollPosition($scroll)
            .scrollDisabled(model.timelineZoom <= 1.001)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.x }) { _, x in offset = x }
            .simultaneousGesture(MagnifyGesture()
                .onChanged { v in
                    if pinchStart == nil {
                        pinchStart = model.timelineZoom
                        let x = v.startLocation.x - offset
                        anchor = (Double(v.startLocation.x / w) * d, x)
                    }
                    model.timelineZoom = min(max(pinchStart! * v.magnification, 1), model.maxTimelineZoom)
                }
                .onEnded { _ in pinchStart = nil; anchor = nil })
            .onChange(of: model.timelineZoom) { _, z in
                // Keep the anchor (the pinch point, else the playhead if it's in view, else the
                // middle of the view) where it was on screen.
                let oldW = w
                let px = CGFloat(model.currentTime / d) * oldW - offset
                let a = anchor ?? ((0...vw).contains(px) ? (model.currentTime, px)
                                   : (Double((offset + vw / 2) / oldW) * d, vw / 2))
                let newW = vw * CGFloat(z)
                let target = min(max(CGFloat(a.t / d) * newW - a.x, 0), max(0, newW - vw))
                DispatchQueue.main.async { scroll.scrollTo(x: target) }
            }
            .onChange(of: model.currentTime) { _, t in
                // Follow the playhead while playing.
                guard model.isPlaying, model.timelineZoom > 1.001 else { return }
                let px = CGFloat(t / d) * w
                if px < offset || px > offset + vw - 12 {
                    scroll.scrollTo(x: min(max(px - vw * 0.08, 0), max(0, w - vw)))
                }
            }
        }
    }

    private func strip(w: CGFloat, vw: CGFloat, fullH: CGFloat, d: Double) -> some View {
        let h: CGFloat = 64
        let x: (Double) -> CGFloat = { CGFloat(min(max($0 / d, 0), 1)) * w }
        let inX = x(model.settings.trimStart), outX = x(model.trimEnd)
        return ZStack(alignment: .topLeading) {
            // Filmstrip: one thumbnail per ~90 px of the zoomed width, each from its own moment.
            let frames = model.filmstrip
            let count = max(1, Int(w / 90))
            HStack(spacing: 0) {
                if !frames.isEmpty {
                    ForEach(0..<count, id: \.self) { i in
                        let f = min(frames.count - 1, Int((Double(i) + 0.5) / Double(count) * Double(frames.count)))
                        Image(decorative: frames[f], scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: w / CGFloat(count), height: h - 14)
                            .clipped()
                    }
                }
            }
            .frame(width: w, height: h - 14, alignment: .leading)
            .background(Theme.raised)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .offset(y: 14)

            // Trimmed-out regions
            Rectangle().fill(.black.opacity(0.62))
                .frame(width: inX, height: h - 14).offset(y: 14)
            Rectangle().fill(.black.opacity(0.62))
                .frame(width: max(0, w - outX), height: h - 14).offset(x: outX, y: 14)

            // Selected range
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Theme.trim, lineWidth: 2.5)
                .frame(width: max(outX - inX, 4), height: h - 14)
                .offset(x: inX, y: 14)
                .allowsHitTesting(false)

            // Click markers (ruler row)
            ForEach(Array(model.clickTimes.enumerated()), id: \.offset) { _, t in
                Capsule().fill(Color.accentColor.opacity(0.9))
                    .frame(width: 2, height: 7)
                    .offset(x: x(t) - 1, y: 3)
            }

            handle(at: inX, h: h, edge: .leading) { model.setTrimStart(Double($0 / w) * d) }
            handle(at: outX, h: h, edge: .trailing) { model.setTrimEnd(Double($0 / w) * d) }

            // Region lanes
            ForEach(Array(model.visibleLanes.enumerated()), id: \.element) { i, kind in
                RegionLane(model: model, kind: kind, width: w, duration: d)
                    .frame(width: w, height: Self.laneStep - 4)
                    .offset(y: h + 4 + CGFloat(i) * Self.laneStep)
            }

            // The audio track's waveform (only the part in view is drawn).
            if !model.audioWaveform.isEmpty {
                AudioLane(model: model, width: w, duration: d, visible: offset..<(offset + vw))
                    .frame(width: vw, height: Self.audioLaneHeight)
                    .offset(x: offset, y: h + 4 + CGFloat(model.visibleLanes.count) * Self.laneStep)
                    .allowsHitTesting(false)
            }

            // Playhead
            let px = x(model.currentTime)
            Rectangle().fill(Theme.playhead).frame(width: 1.5, height: fullH - 4).offset(x: px - 0.75, y: 4)
                .allowsHitTesting(false)
            Triangle().fill(Theme.playhead).frame(width: 11, height: 7).offset(x: px - 5.5, y: 0)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            model.player.pause()
            model.seek(to: Double(min(max(v.location.x, 0), w) / w) * d)
        })
        .coordinateSpace(name: "timeline")
    }

    private func handle(at px: CGFloat, h: CGFloat, edge: HorizontalEdge, onDrag: @escaping (CGFloat) -> Void) -> some View {
        let width: CGFloat = 11
        return UnevenRoundedRectangle(
            topLeadingRadius: edge == .leading ? 5 : 0, bottomLeadingRadius: edge == .leading ? 5 : 0,
            bottomTrailingRadius: edge == .trailing ? 5 : 0, topTrailingRadius: edge == .trailing ? 5 : 0)
            .fill(Theme.trim)
            .overlay(
                Image(systemName: edge == .leading ? "chevron.compact.left" : "chevron.compact.right")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.black.opacity(0.7))
            )
            .frame(width: width, height: h - 14)
            .offset(x: edge == .leading ? px : px - width, y: 14)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                .onChanged { onDrag($0.location.x) })
    }
}

/// One timeline lane of regions. Click a region to select it (Delete removes it), drag it to
/// move it, drag its ends to resize (they snap to the playhead). Double-click empty lane
/// space to add one there.
private struct RegionLane: View {
    @ObservedObject var model: EditorModel
    let kind: EditorModel.RegionKind
    let width: CGFloat
    let duration: Double
    @ViewState private var dragStart: TimeRange?
    private static let grip: CGFloat = 8

    private var regions: [TimeRange] { model.settings[keyPath: kind.keyPath] }
    private var tint: Color {
        switch kind {
        case .flat: Color(red: 0.62, green: 0.48, blue: 1.0)
        case .noZoom: Color(red: 0.25, green: 0.75, blue: 0.9)
        case .focus: Color(red: 0.45, green: 0.85, blue: 0.45)
        case .highlight: Color(red: 1.0, green: 0.45, blue: 0.6)
        case .blur: Color(red: 1.0, green: 0.62, blue: 0.3)
        }
    }
    private var laneLabel: String {
        switch kind {
        case .flat: "3D"
        case .noZoom: "ZOOM"
        case .focus: "FOCUS"
        case .highlight: "HIGHLIGHT"
        case .blur: "BLUR"
        }
    }

    var body: some View {
        let x: (Double) -> CGFloat = { CGFloat(min(max($0 / duration, 0), 1)) * width }
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4).fill(Theme.raised.opacity(0.6))
                .overlay(alignment: .leading) {
                    Text(laneLabel)
                        .font(.system(size: 8.5, weight: .bold)).tracking(0.6)
                        .foregroundStyle(Theme.faint).padding(.leading, 6)
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    model.seek(to: Double(location.x / width) * duration)
                    model.addRegion(kind)
                }
                .onTapGesture { location in
                    model.selectedRegion = nil
                    model.player.pause()
                    model.seek(to: Double(location.x / width) * duration)
                }

            ForEach(Array(regions.enumerated()), id: \.offset) { index, r in
                let x0 = x(r.start), x1 = x(r.end)
                let selected = model.selectedRegion == EditorModel.RegionRef(kind: kind, index: index)
                RoundedRectangle(cornerRadius: 4)
                    .fill(tint.opacity(selected ? 1 : 0.8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Color.white, lineWidth: selected ? 2 : 0)
                    }
                    .overlay {
                        Text(kind.title)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.black.opacity(0.75))
                            .lineLimit(1)
                            .padding(.horizontal, Self.grip)
                    }
                    .overlay {
                        if selected && x1 - x0 > 3 * Self.grip {
                            // Grips on the ends: drag them to set the start and end.
                            HStack {
                                Capsule().fill(.black.opacity(0.45)).frame(width: 2, height: 9)
                                Spacer()
                                Capsule().fill(.black.opacity(0.45)).frame(width: 2, height: 9)
                            }
                            .padding(.horizontal, 3)
                        }
                    }
                    .frame(width: max(x1 - x0, 6))
                    .offset(x: x0)
                    .highPriorityGesture(drag(index, r, edge: nil))
                    .onTapGesture(count: 2) {
                        switch kind {
                        case .blur: model.editingBlur = index
                        case .focus: model.editingFocus = index
                        case .highlight: model.select(kind, index)
                        default: model.removeRegion(kind, index)
                        }
                    }
                    .onTapGesture { model.select(kind, index) }
                    .contextMenu {
                        if kind == .blur { Button("Edit Blur Areas…") { model.editingBlur = index } }
                        if kind == .focus { Button("Choose Focus Point…") { model.editingFocus = index } }
                        Button("Remove \(kind.title) Region") { model.removeRegion(kind, index) }
                    }
                    .help(kind == .blur
                          ? "Blur: click to select, double-click to draw the areas to hide, drag to move, drag the ends to resize"
                          : kind == .focus
                          ? "Focus: click to select and drag its point on the video. Drag to move, drag the ends to resize, double-click for the point editor"
                          : kind == .highlight
                          ? "Highlight: click to select, then drag an oval around what to circle on the video. Drag to move, drag the ends to resize (it paints on at the start and wipes off at the end)"
                          : "\(kind.title): click to select, drag to move, drag the ends to resize, double-click to remove")
                edgeHandle(at: x0 - 2, index: index, r: r, edge: .leading)
                edgeHandle(at: x1 - Self.grip + 2, index: index, r: r, edge: .trailing)
            }
        }
    }

    private func edgeHandle(at px: CGFloat, index: Int, r: TimeRange, edge: HorizontalEdge) -> some View {
        Rectangle().fill(Color.white.opacity(0.001))
            .frame(width: Self.grip)
            .offset(x: px)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .highPriorityGesture(drag(index, r, edge: edge))
    }

    /// Moves the region (edge nil) or one of its ends, relative to where the drag began.
    /// Edges within a few pixels of the playhead snap to it.
    private func drag(_ index: Int, _ r: TimeRange, edge: HorizontalEdge?) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                let start = dragStart ?? r
                if dragStart == nil {
                    dragStart = r
                    model.select(kind, index)
                }
                let dt = Double(v.translation.width / width) * duration
                let snap = 6 / Double(width) * duration
                let ph = model.currentTime
                func snapped(_ t: Double) -> Double { abs(t - ph) < snap ? ph : t }
                var next = start
                switch edge {
                case .leading?: next.start = min(snapped(start.start + dt), start.end - 0.2)
                case .trailing?: next.end = max(snapped(start.end + dt), start.start + 0.2)
                case nil:
                    next.start += dt; next.end += dt
                    let len = start.end - start.start
                    if snapped(next.start) != next.start { next.start = ph; next.end = ph + len }
                    else if snapped(next.end) != next.end { next.end = ph; next.start = ph - len }
                }
                model.setRegion(kind, index, next)
            }
            .onEnded { _ in dragStart = nil }
    }
}

/// The audio track as a waveform, lined up with the recording. Drawn for the visible part
/// of a (possibly zoomed) timeline `width` wide, of which `visible` is on screen.
private struct AudioLane: View {
    @ObservedObject var model: EditorModel
    let width: CGFloat
    let duration: Double
    let visible: Range<CGFloat>

    var body: some View {
        let peaks = model.audioWaveform
        let step = EditorModel.waveformStep
        let name = model.settings.audioPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4).fill(Theme.raised.opacity(0.6))
            Canvas { ctx, size in
                let mid = size.height / 2, amp = size.height / 2 - 2
                var path = Path()
                // One bar per pixel column: the loudest moment in it.
                for col in 0..<Int(size.width) {
                    let x0 = visible.lowerBound + CGFloat(col), x1 = x0 + 1
                    let t0 = Double(x0 / width) * duration, t1 = Double(x1 / width) * duration
                    let b0 = max(0, Int(t0 / step)), b1 = min(peaks.count, max(b0 + 1, Int((t1 / step).rounded(.up))))
                    guard b0 < b1 else { continue }
                    var v: Float = 0
                    for b in b0..<b1 { v = max(v, peaks[b]) }
                    let hgt = max(0.5, CGFloat(v) * amp)
                    path.addRect(CGRect(x: CGFloat(col), y: mid - hgt, width: 1, height: hgt * 2))
                }
                ctx.fill(path, with: .color(Color(red: 0.4, green: 0.8, blue: 0.75).opacity(0.85)))
            }
            HStack(spacing: 4) {
                Image(systemName: "music.note").font(.system(size: 8.5, weight: .bold))
                Text(name).font(.system(size: 8.5, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(Theme.faint)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Capsule().fill(Theme.panel.opacity(0.75)))
            .padding(.leading, 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.midX, y: r.maxY))
            p.closeSubpath()
        }
    }
}

// MARK: - Inspector

private struct Inspector: View {
    @ObservedObject var model: EditorModel

    private var s: Binding<EditSettings> { $model.settings }
    @ViewState private var backgroundTab: BackgroundTab?
    @ObservedObject private var library = GradientLibrary.shared
    /// The saved gradient being made or edited (shows the gradient editor).
    @ViewState private var editingGradient: CustomGradient?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Inspector").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer()
                if let meta = model.meta {
                    Text("\(Int(meta.contentPixelSize.width))×\(Int(meta.contentPixelSize.height)) source")
                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Theme.faint)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }

            ScrollView {
                VStack(spacing: 0) {
                    if model.isStill {
                        background
                        frame
                        stillCamera
                        privacy
                        stillOutput
                    } else {
                        background
                        frame
                        camera
                        cursor
                        clicks
                        highlightStyle
                        if model.hasShortcuts { keystrokes }
                        audio
                        motionBlur
                        output
                    }
                }
            }
        }
    }

    private enum BackgroundTab: String, CaseIterable { case gradients = "Gradients", wallpapers = "Wallpapers", custom = "Custom" }

    private var currentTab: BackgroundTab {
        switch model.settings.backgroundKind {
        case .gradient: .gradients
        case .image where WallpaperLibrary.contains(path: model.settings.imagePath): .wallpapers
        default: .custom
        }
    }

    private var background: some View {
        InspectorSection(title: "Background", reset: sectionReset { $0.backgroundKind = $1.backgroundKind; $0.gradientIndex = $1.gradientIndex; $0.customGradient = $1.customGradient; $0.solidColor = $1.solidColor; $0.imagePath = $1.imagePath; $0.backgroundBlur = $1.backgroundBlur }) {
            Picker("", selection: Binding(get: { backgroundTab ?? currentTab }, set: { backgroundTab = $0 })) {
                ForEach(BackgroundTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            switch backgroundTab ?? currentTab {
            case .gradients:
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(Presets.gradients.indices, id: \.self) { i in
                        let p = Presets.gradients[i]
                        let on = model.settings.backgroundKind == .gradient && model.settings.customGradient == nil
                            && model.settings.gradientIndex == i
                        RoundedRectangle(cornerRadius: 6)
                            .fill(LinearGradient(colors: [p.a.color, p.b.color], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(height: 34)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.white : Theme.stroke, lineWidth: on ? 2 : 1))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.settings.gradientIndex = i
                                model.settings.customGradient = nil
                                model.settings.backgroundKind = .gradient
                            }
                            .help(p.name)
                    }
                    // Saved gradients (shared by all recordings), then + to make one.
                    ForEach(library.gradients) { g in
                        let on = model.settings.backgroundKind == .gradient && model.settings.customGradient?.id == g.id
                        RoundedRectangle(cornerRadius: 6)
                            .fill(LinearGradient(colors: [g.a.color, g.b.color], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(height: 34)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.white : Theme.stroke, lineWidth: on ? 2 : 1))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.settings.customGradient = g
                                model.settings.backgroundKind = .gradient
                            }
                            .contextMenu {
                                Button("Edit “\(g.name)”…") { editingGradient = g }
                                Button("Delete “\(g.name)”", role: .destructive) { library.delete(g.id) }
                            }
                            .help("\(g.name) (your gradient; right-click to edit or delete)")
                    }
                    Button {
                        // Start from the gradient in use.
                        let cur = model.settings.customGradient
                            ?? Presets.gradients[min(max(model.settings.gradientIndex, 0), Presets.gradients.count - 1)]
                                .asCustom
                        editingGradient = CustomGradient(name: "My Gradient", a: cur.a, b: cur.b)
                    } label: {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Theme.stroke, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .frame(height: 34)
                            .overlay(Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.dim))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Make your own gradient and save it for all your recordings")
                }
                .sheet(item: $editingGradient) { g in
                    GradientEditor(gradient: g, isNew: !library.gradients.contains { $0.id == g.id }) { saved in
                        library.save(saved)
                        model.settings.customGradient = saved
                        model.settings.backgroundKind = .gradient
                    }
                }
            case .wallpapers:
                if WallpaperLibrary.all.isEmpty {
                    Text("No macOS wallpapers found on this Mac.").font(.system(size: 11)).foregroundStyle(Theme.faint)
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                            ForEach(WallpaperLibrary.all) { w in
                                WallpaperThumb(wallpaper: w,
                                               selected: model.settings.backgroundKind == .image && model.settings.imagePath == w.url.path)
                                    .onTapGesture {
                                        model.settings.imagePath = w.url.path
                                        model.settings.backgroundKind = .image
                                    }
                            }
                        }
                    }
                    .frame(maxHeight: 206)
                }
            case .custom:
                InspectorRow("Colour", reset: r(\.solidColor)) {
                    HStack(spacing: 8) {
                        ColorPicker(selection: Binding(get: { model.settings.solidColor.color },
                                                      set: { model.settings.solidColor = RGBA($0); model.settings.backgroundKind = .solid }),
                                    supportsOpacity: false) { EmptyView() }
                            .labelsHidden()
                        Button("Use Solid") { model.settings.backgroundKind = .solid }
                            .buttonStyle(ChipStyle(selected: model.settings.backgroundKind == .solid))
                    }
                }
                InspectorRow("Image") {
                    HStack(spacing: 6) {
                        Button("Choose…") { model.chooseImage() }
                            .buttonStyle(ChipStyle(selected: currentTab == .custom && model.settings.backgroundKind == .image))
                        Button("My Desktop") { model.useWallpaper() }
                            .buttonStyle(ChipStyle())
                    }
                }
            }

            if model.settings.backgroundKind == .image {
                LabeledSlider("Blur", value: s.backgroundBlur, range: 0...1, reset: r(\.backgroundBlur))
            }
        }
    }

    private var frame: some View {
        InspectorSection(title: "Frame", reset: sectionReset { $0.aspect = $1.aspect; $0.padding = $1.padding; $0.cornerRadius = $1.cornerRadius; $0.shadow = $1.shadow; $0.popupShadow = $1.popupShadow }) {
            InspectorRow("Aspect", reset: r(\.aspect)) {
                Picker("", selection: s.aspect) {
                    ForEach(AspectPreset.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .controlSize(.small)
            }
            LabeledSlider("Padding", value: s.padding, range: 0...0.25, reset: r(\.padding))
            LabeledSlider("Corners", value: s.cornerRadius, range: 0...60, reset: r(\.cornerRadius))
            LabeledSlider("Shadow", value: s.shadow, range: 0...1, reset: r(\.shadow))
            if model.meta?.window != nil {
                LabeledSlider("Popup shadow", value: s.popupShadow, range: 0...1, reset: r(\.popupShadow))
            }
        }
    }

    private var cursor: some View {
        InspectorSection(title: "Cursor", reset: sectionReset { $0.showCursor = $1.showCursor; $0.cursorStyle = $1.cursorStyle; $0.cursorSize = $1.cursorSize; $0.cursorMotion = $1.cursorMotion; $0.arcCurve = $1.arcCurve; $0.smoothing = $1.smoothing; $0.pressEffect = $1.pressEffect; $0.hideCursorOutside = $1.hideCursorOutside }) {
            toggleRow("Visible", s.showCursor, reset: r(\.showCursor))
            InspectorRow("Style", reset: r(\.cursorStyle)) { Spacer(minLength: 0) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(CursorStyle.allCases) { style in
                    OptionTile(title: style.rawValue, selected: model.settings.cursorStyle == style) {
                        if style == .system {
                            Image(systemName: "character.cursor.ibeam")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Theme.text)
                        } else {
                            Image(decorative: Art.cursor(style).image, scale: 4)
                                .resizable().interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 22)
                        }
                    }
                    .onTapGesture { model.settings.cursorStyle = style }
                    .help(style == .system ? "The real cursors as recorded (arrows, I-beams, hands…)" : style.rawValue)
                }
            }
            LabeledSlider("Size", value: s.cursorSize, range: 0.6...3, reset: r(\.cursorSize))
            InspectorRow("Motion", reset: r(\.cursorMotion)) {
                Picker("", selection: s.cursorMotion) {
                    ForEach(CursorMotion.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }
            switch model.settings.cursorMotion {
            case .arcs:
                LabeledSlider("Curve", value: s.arcCurve, range: 0...1, reset: r(\.arcCurve))
                Text("Glides in arcs between your clicks and the places you paused for a second or more.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
            case .smooth:
                LabeledSlider("Smoothing", value: s.smoothing, range: 0...1, reset: r(\.smoothing))
            case .raw:
                EmptyView()
            }
            toggleRow("Press", s.pressEffect, reset: r(\.pressEffect))
            if model.meta?.sourceKind == .window {
                toggleRow("Hide outside", s.hideCursorOutside, reset: r(\.hideCursorOutside))
            }
        }
    }

    private var clicks: some View {
        InspectorSection(title: "Clicks", reset: sectionReset { $0.showClicks = $1.showClicks; $0.clickEffect = $1.clickEffect; $0.clickColor = $1.clickColor; $0.clickSize = $1.clickSize }) {
            InspectorRow("Effect", reset: currentEffect == model.defaults.clickEffect ? nil : {
                model.settings.clickEffect = model.defaults.clickEffect
                model.settings.showClicks = model.defaults.showClicks
            }) { Spacer(minLength: 0) }
            effectGrid(ClickEffect.allCases)
            if currentEffect != .none {
                InspectorRow("Colour", reset: r(\.clickColor)) {
                    ColorPicker("", selection: Binding(get: { model.settings.clickColor.color },
                                                       set: { model.settings.clickColor = RGBA($0) }), supportsOpacity: false)
                        .labelsHidden()
                }
                LabeledSlider("Size", value: s.clickSize, range: 0.5...2, reset: r(\.clickSize))
            }
        }
    }

    /// Reset action for one setting, or nil when it's already at this recording's default.
    private func r<T: Equatable>(_ kp: WritableKeyPath<EditSettings, T>) -> (() -> Void)? {
        let d = model.defaults[keyPath: kp]
        guard model.settings[keyPath: kp] != d else { return nil }
        return { model.settings[keyPath: kp] = d }
    }

    /// Reset action for a group of settings, or nil when none of them differ from the defaults.
    private func sectionReset(_ apply: (inout EditSettings, EditSettings) -> Void) -> (() -> Void)? {
        var reset = model.settings
        apply(&reset, model.defaults)
        guard reset != model.settings else { return nil }
        return { model.settings = reset; backgroundTab = nil }
    }

    private func effectGrid(_ effects: [ClickEffect]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
            ForEach(effects) { effect in
                OptionTile(title: effect.rawValue, selected: currentEffect == effect) {
                    if effect == .none {
                        Image(systemName: "nosign").font(.system(size: 15)).foregroundStyle(Theme.dim)
                    } else {
                        ClickEffectIcon(effect: effect, color: model.settings.clickColor.color)
                    }
                }
                .onTapGesture {
                    model.settings.clickEffect = effect
                    model.settings.showClicks = effect != .none
                }
            }
        }
    }

    private var currentEffect: ClickEffect {
        model.settings.showClicks ? model.settings.clickEffect : .none
    }

    /// Auto-zoom and 3D, switched on side by side, each with its settings below.
    private var camera: some View {
        InspectorSection(title: "Camera", reset: sectionReset { $0.autoZoom = $1.autoZoom; $0.zoomLevel = $1.zoomLevel; $0.zoomEasing = $1.zoomEasing; $0.zoomDuration = $1.zoomDuration; $0.zoomOnTyping = $1.zoomOnTyping; $0.threeD = $1.threeD; $0.turn = $1.turn; $0.tilt = $1.tilt; $0.threeDMotion = $1.threeDMotion; $0.introFlat = $1.introFlat }) {
            HStack(spacing: 8) {
                cameraSwitch("Auto-zoom", systemImage: "plus.magnifyingglass", isOn: s.autoZoom)
                cameraSwitch("3D", systemImage: "cube", isOn: s.threeD)
            }
            if model.settings.autoZoom || !model.settings.focusRegions.isEmpty {
                subheading("Zoom")
                LabeledSlider("Amount", value: s.zoomLevel, range: 1.2...3, format: "%.1f×", reset: r(\.zoomLevel))
                InspectorRow("Curve", reset: r(\.zoomEasing)) {
                    HStack(spacing: 8) {
                        Picker("", selection: s.zoomEasing) {
                            ForEach(ZoomEasing.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        EasingGraph(easing: model.settings.zoomEasing)
                            .frame(width: 40, height: 26)
                    }
                }
                LabeledSlider("Speed", value: s.zoomDuration, range: 0.4...2, format: "%.1fs", reset: r(\.zoomDuration))
                if model.hasTyping && model.settings.autoZoom {
                    toggleRow("Follow typing", s.zoomOnTyping, reset: r(\.zoomOnTyping))
                }
            }
            if model.settings.threeD {
                subheading("3D")
                LabeledSlider("Turn", value: s.turn, range: -35...35, format: "%.0f°", reset: r(\.turn))
                LabeledSlider("Tilt", value: s.tilt, range: -35...35, format: "%.0f°", reset: r(\.tilt))
                LabeledSlider("Motion", value: s.threeDMotion, range: 0...1, reset: r(\.threeDMotion))
                toggleRow("Start straight-on", s.introFlat, reset: r(\.introFlat))
                Text("Turns toward the action, leans with movement and flattens while zoomed. Starts straight-on and eases into 3D once you start clicking or moving.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Screenshot sections

    /// Screenshots: a fixed 3D pose (no zoom, nothing reactive).
    private var stillCamera: some View {
        InspectorSection(title: "Camera", reset: sectionReset { $0.threeD = $1.threeD; $0.turn = $1.turn; $0.tilt = $1.tilt }) {
            cameraSwitch("3D", systemImage: "cube", isOn: s.threeD)
            if model.settings.threeD {
                LabeledSlider("Turn", value: s.turn, range: -35...35, format: "%.0f°", reset: r(\.turn))
                LabeledSlider("Tilt", value: s.tilt, range: -35...35, format: "%.0f°", reset: r(\.tilt))
            }
        }
    }

    private var privacy: some View {
        let boxes = model.settings.blurRegions.reduce(0) { $0 + $1.rects.count }
        return InspectorSection(title: "Blur", reset: boxes > 0 ? { model.settings.blurRegions = [] } : nil) {
            HStack {
                Text(boxes == 0 ? "No blurred areas" : "\(boxes) blurred area\(boxes == 1 ? "" : "s")")
                    .font(.system(size: 12)).foregroundStyle(Theme.dim)
                Spacer()
                Button(boxes == 0 ? "Add…" : "Edit…") { model.editStillBlur() }
                    .buttonStyle(ChipStyle()).fixedSize()
            }
            Text("Draw boxes over anything private; they're blurred beyond reading.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var stillOutput: some View {
        InspectorSection(title: "Output", reset: sectionReset { $0.resolution = $1.resolution; $0.sharpUpscale = $1.sharpUpscale }) {
            InspectorRow("Resolution", reset: r(\.resolution)) {
                Picker("", selection: s.resolution) {
                    Text("720p").tag(720)
                    Text("1080p").tag(1080)
                    Text("1440p").tag(1440)
                    Text("4K").tag(2160)
                }
                .labelsHidden()
                .controlSize(.small)
            }
            toggleRow("Sharp upscaling", s.sharpUpscale, reset: r(\.sharpUpscale))
                .help("When the screenshot is shown larger than it was captured, enlarge it with a high-quality filter and sharpen text edges")
            if let meta = model.meta {
                let size = Layout.outputSize(meta: meta, settings: model.settings)
                let enlarge = Self.enlargement(meta: meta, settings: model.settings, output: size)
                if enlarge > 1.05 {
                    Text(String(format: "Screenshot is enlarged %.1f×.", enlarge))
                        .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                }
                Text("\(Int(size.width)) × \(Int(size.height)) · PNG")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.faint)
            }
        }
    }

    /// A large on/off tile for a camera feature.
    private func cameraSwitch(_ title: String, systemImage: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Theme.faint)
            }
            .foregroundStyle(isOn.wrappedValue ? Theme.text : Theme.dim)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 7).fill(isOn.wrappedValue ? Color.accentColor.opacity(0.18) : Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isOn.wrappedValue ? Color.accentColor.opacity(0.7) : Theme.stroke))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func subheading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9.5, weight: .bold)).tracking(0.6)
            .foregroundStyle(Theme.faint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    /// Brush colour and size, shared by every highlight.
    private var highlightStyle: some View {
        InspectorSection(title: "Highlights", reset: sectionReset { $0.highlightColor = $1.highlightColor; $0.highlightSize = $1.highlightSize }) {
            InspectorRow("Colour", reset: r(\.highlightColor)) {
                ColorPicker("", selection: Binding(get: { model.settings.highlightColor.color },
                                                   set: { model.settings.highlightColor = RGBA($0) }), supportsOpacity: true)
                    .labelsHidden()
            }
            LabeledSlider("Brush", value: s.highlightSize, range: 0.4...2.5, format: "%.1f×", reset: r(\.highlightSize))
            Text(model.settings.highlights.isEmpty
                 ? "Add one with + Highlight, then drag an oval around what to circle. It's painted on, then wiped off."
                 : "\(model.settings.highlights.count) highlight\(model.settings.highlights.count == 1 ? "" : "s"). Select one in the timeline to redraw it.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A track to play along with the recording, shown under the timeline and put in movie exports.
    private var audio: some View {
        InspectorSection(title: "Audio", reset: sectionReset { $0.playAudio = $1.playAudio; $0.audioPath = $1.audioPath; $0.exportAudio = $1.exportAudio }) {
            InspectorRow("Play audio", reset: r(\.playAudio)) {
                Toggle("", isOn: Binding(get: { model.settings.playAudio }, set: { on in
                    if on && model.settings.audioPath == nil { model.chooseAudio() } else { model.settings.playAudio = on }
                }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
            HStack(spacing: 6) {
                Image(systemName: "music.note").font(.system(size: 11)).foregroundStyle(Theme.dim)
                Text(model.settings.audioPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No track chosen")
                    .font(.system(size: 11.5))
                    .foregroundStyle(model.audioMissing ? Theme.record : model.settings.audioPath == nil ? Theme.faint : Theme.text)
                    .lineLimit(1).truncationMode(.middle)
                    .help(model.settings.audioPath ?? "")
                Spacer(minLength: 4)
                Button("Choose…") { model.chooseAudio() }
                    .buttonStyle(ChipStyle()).fixedSize()
            }
            if model.settings.playAudio {
                toggleRow("Include in export", s.exportAudio, reset: r(\.exportAudio))
            }
            Text(model.audioMissing ? "This file can’t be found. Choose it again to play it."
                 : "Plays along, lined up as it was while recording, and is shown under the timeline. Movie exports include it (GIFs have no sound).")
                .font(.system(size: 10.5)).foregroundStyle(model.audioMissing ? Theme.record : Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var keystrokes: some View {
        InspectorSection(title: "Keystrokes", reset: sectionReset { $0.showKeys = $1.showKeys; $0.keySize = $1.keySize }) {
            toggleRow("Show shortcuts", s.showKeys, reset: r(\.showKeys))
            if model.settings.showKeys {
                LabeledSlider("Size", value: s.keySize, range: 0.6...1.6, format: "%.1f×", reset: r(\.keySize))
            }
            Text("Shortcuts like ⌘C appear as keycaps at the bottom of the video. Plain typing isn’t shown.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var motionBlur: some View {
        InspectorSection(title: "Motion Blur", reset: sectionReset { $0.motionBlur = $1.motionBlur; $0.blurCursor = $1.blurCursor; $0.blurCamera = $1.blurCamera }) {
            LabeledSlider("Amount", value: s.motionBlur, range: 0...1, reset: r(\.motionBlur))
            if model.settings.motionBlur > 0.001 {
                toggleRow("Cursor", s.blurCursor, reset: r(\.blurCursor))
                toggleRow("Pan & zoom", s.blurCamera, reset: r(\.blurCamera))
                Text("Blurs movement the way a camera shutter would. Still moments stay sharp.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
            }
        }
    }

    /// How much larger than captured the recording appears in the output (before zoom).
    static func enlargement(meta: RecordingMeta, settings: EditSettings, output: CGSize) -> Double {
        let short = min(output.width, output.height)
        let pad = settings.padding * short
        let w = Double(meta.contentPixelSize.width), h = Double(meta.contentPixelSize.height)
        return min((output.width - 2 * pad) / w, (output.height - 2 * pad) / h)
    }

    private var output: some View {
        InspectorSection(title: "Output", reset: sectionReset { $0.resolution = $1.resolution; $0.codec = $1.codec; $0.sharpUpscale = $1.sharpUpscale; $0.smoothMotion = $1.smoothMotion }) {
            InspectorRow("Resolution", reset: r(\.resolution)) {
                Picker("", selection: s.resolution) {
                    Text("720p").tag(720)
                    Text("1080p").tag(1080)
                    Text("1440p").tag(1440)
                    Text("4K").tag(2160)
                }
                .labelsHidden()
                .controlSize(.small)
            }
            InspectorRow("Codec", reset: r(\.codec)) {
                Picker("", selection: s.codec) {
                    ForEach(ExportCodec.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }
            toggleRow("Sharp upscaling", s.sharpUpscale, reset: r(\.sharpUpscale))
                .help("When the recording is shown larger than it was captured (small windows, zooms), enlarge it with a high-quality filter and sharpen text edges")
            if SmoothMotion.isSupported {
                toggleRow("Smooth motion", s.smoothMotion, reset: r(\.smoothMotion))
                    .help("Fills in frames that apps skipped while scrolling or animating (many redraw at 30 fps), using optical-flow interpolation")
                if let p = model.smoothProgress {
                    HStack(spacing: 8) {
                        ProgressView(value: p).progressViewStyle(.linear)
                        Text("\(Int(p * 100))%").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Theme.faint)
                    }
                    Text("Building the smoothed copy… you can keep editing.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                }
            }
            if let meta = model.meta {
                let size = Layout.outputSize(meta: meta, settings: model.settings)
                let enlarge = Self.enlargement(meta: meta, settings: model.settings, output: size)
                if enlarge > 1.05 {
                    Text(String(format: "Recording is enlarged %.1f× (%.1f× when zoomed in).", enlarge,
                                enlarge * (model.settings.autoZoom || !model.settings.focusRegions.isEmpty ? model.settings.zoomLevel : 1)))
                        .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
                }
                Text("\(Int(size.width)) × \(Int(size.height)) · 60 fps · \(model.settings.codec.fileExtension.uppercased())")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.faint)
            }
        }
    }

    private func toggleRow(_ label: String, _ binding: Binding<Bool>, reset: (() -> Void)? = nil) -> some View {
        InspectorRow(label, reset: reset) {
            Toggle("", isOn: binding).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
    }
}

/// Selectable tile with a small preview and a caption.
struct OptionTile<Preview: View>: View {
    let title: String
    let selected: Bool
    @ViewBuilder var preview: Preview
    @ViewState private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            preview.frame(height: 26)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(selected ? Color.white : Theme.dim)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(selected ? Color.accentColor.opacity(0.4) : hovering ? Theme.hover : Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(selected ? Color.accentColor : Theme.stroke, lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Static icon of a click effect, built from the same frames the renderer draws.
struct ClickEffectIcon: View {
    let effect: ClickEffect
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            switch effect {
            case .confetti:
                var rng = SplitMix(seed: 7)
                for _ in 0..<14 {
                    let a = (0.05 + 0.9 * rng.unit()) * .pi, d = 4 + 10 * rng.unit()
                    let p = CGPoint(x: c.x + cos(a) * d * 1.2, y: c.y - sin(a) * d + 3)
                    var piece = ctx
                    piece.translateBy(x: p.x, y: p.y)
                    piece.rotate(by: .radians(rng.unit() * .pi))
                    let col = NSColor(calibratedHue: rng.unit(), saturation: 0.72, brightness: 1, alpha: 1)
                    piece.fill(Path(roundedRect: CGRect(x: -2.2, y: -1.2, width: 4.4, height: 2.4), cornerRadius: 0.6),
                               with: .color(Color(nsColor: col)))
                }
                return
            default:
                break
            }
            var img = ctx.resolve(Image(decorative: Art.effect(effect), scale: 1).renderingMode(.template))
            img.shading = .color(color)
            // A representative moment of the animation: ~35% through.
            for (radius, alpha) in FrameRenderer.effectFrames(effect, age: effect.duration * 0.35) {
                let r = min(size.height / 2, radius * 0.42)
                var layer = ctx
                layer.opacity = Double(min(1, alpha * 1.4))
                layer.draw(img, in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
            // the cursor tip
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)), with: .color(.white))
        }
        .frame(width: 34)
    }
}

/// Small plot of an easing curve (time → progress).
private struct EasingGraph: View {
    let easing: ZoomEasing

    var body: some View {
        Canvas { ctx, size in
            let inset: CGFloat = 3
            let w = size.width - inset * 2, h = size.height - inset * 2
            // progress can overshoot past 1, so scale to fit 0…1.15
            let top = 1.15
            func pt(_ u: Double) -> CGPoint {
                CGPoint(x: inset + w * u, y: inset + h * (1 - easing.apply(u) / top))
            }
            var path = Path()
            path.move(to: pt(0))
            for i in 1...40 { path.addLine(to: pt(Double(i) / 40)) }
            var baseline = Path()
            baseline.move(to: CGPoint(x: inset, y: inset + h * (1 - 1 / top)))
            baseline.addLine(to: CGPoint(x: inset + w, y: inset + h * (1 - 1 / top)))
            ctx.stroke(baseline, with: .color(Theme.stroke), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            ctx.stroke(path, with: .color(Theme.trim), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.stroke))
    }
}

extension RGBA {
    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }

    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: ns.redComponent, g: ns.greenComponent, b: ns.blueComponent, a: ns.alphaComponent)
    }
}
