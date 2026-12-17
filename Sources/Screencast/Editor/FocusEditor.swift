import SwiftUI

/// Sheet for choosing where a Focus region points the camera: the whole recording is shown
/// as a still, and clicking (or dragging) places the point. The bright frame shows what the
/// camera will have in view once it has panned and zoomed there.
struct FocusEditor: View {
    @ObservedObject var model: EditorModel
    let index: Int
    @Environment(\.dismiss) private var dismiss
    @ViewState private var still: CGImage?

    private var region: FocusRegion? {
        model.settings.focusRegions.indices.contains(index) ? model.settings.focusRegions[index] : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Focus Point").font(.system(size: 14, weight: .semibold))
                if let r = region {
                    Text("\(timecode(r.start)) – \(timecode(r.end))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dim)
                }
                Spacer()
                Text("Click where the camera should pan and zoom to · drag to fine-tune")
                    .font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
            GeometryReader { geo in
                let aspect = still.map { CGFloat($0.width) / CGFloat($0.height) }
                    ?? CGFloat(model.meta.map { Double($0.contentPixelSize.width) / Double($0.contentPixelSize.height) } ?? 16 / 9)
                let fit = min(geo.size.width / aspect, geo.size.height)
                let size = CGSize(width: fit * aspect, height: fit)
                canvas(size: size)
                    .frame(width: size.width, height: size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 14) {
                Button("Remove Region", role: .destructive) {
                    model.editingFocus = nil
                    model.removeRegion(.focus, index)
                }
                Spacer()
                Text("Zoom").font(.system(size: 12)).foregroundStyle(Theme.dim)
                Slider(value: $model.settings.zoomLevel, in: 1.2...3).frame(width: 160).controlSize(.small)
                Text(String(format: "%.1f×", model.settings.zoomLevel))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim).frame(width: 32, alignment: .leading)
                    .help("The Camera's Zoom amount (shared by all Focus points and auto-zoom)")
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 640)
        .background(Theme.panel)
        .task {
            // The picture as the camera arrives (or at the playhead, if it's inside the region).
            guard let r = region else { return }
            let t = model.currentTime >= r.start && model.currentTime < r.end ? model.currentTime : r.start
            still = await model.stillFrame(at: t)
        }
    }

    private func canvas(size: CGSize) -> some View {
        let point = region.map { CGPoint(x: $0.x, y: $0.y) } ?? CGPoint(x: 0.5, y: 0.5)
        let view = viewRect(for: point).map {
            CGRect(x: $0.x * size.width, y: $0.y * size.height, width: $0.w * size.width, height: $0.h * size.height)
        }
        let p = CGPoint(x: point.x * size.width, y: point.y * size.height)
        return ZStack(alignment: .topLeading) {
            Theme.canvas
            if let still {
                Image(decorative: still, scale: 1).resizable()
            } else {
                ProgressView().controlSize(.small).frame(width: size.width, height: size.height)
            }

            if let v = view {
                // Dim what will be out of shot, and outline what will be in it.
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(v)
                }
                .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
                    .frame(width: v.width, height: v.height)
                    .offset(x: v.minX, y: v.minY)
            }

            // The point itself: a target marker.
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.25)).frame(width: 30, height: 30)
                Circle().strokeBorder(Color.white, lineWidth: 2).frame(width: 30, height: 30)
                Circle().fill(Color.white).frame(width: 6, height: 6)
            }
            .shadow(color: .black.opacity(0.5), radius: 3)
            .offset(x: p.x - 15, y: p.y - 15)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
            model.setFocusPoint(index, CGPoint(x: g.location.x / size.width, y: g.location.y / size.height))
        })
        .onHover { inside in
            if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// The zoomed-in view around `p`, matching the export's framing.
    private func viewRect(for p: CGPoint) -> NormRect? {
        guard let meta = model.meta else { return nil }
        return FrameRenderer.zoomedView(on: p, level: model.settings.zoomLevel,
                                        output: Layout.outputSize(meta: meta, settings: model.settings),
                                        source: meta.contentPixelSize,
                                        padding: model.settings.padding)
    }
}
