import SwiftUI

/// Sheet for drawing a blur region's boxes on a still of the recording. Drag on empty space
/// to add a box; drag a box to move it, its corners to resize; × removes it.
struct BlurEditor: View {
    @ObservedObject var model: EditorModel
    let index: Int
    @Environment(\.dismiss) private var dismiss
    @ViewState private var still: CGImage?
    @ViewState private var drawing: NormRect?
    @ViewState private var dragStart: NormRect?

    private var region: BlurRegion? {
        model.settings.blurRegions.indices.contains(index) ? model.settings.blurRegions[index] : nil
    }
    private var rects: [NormRect] { region?.rects ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Blur Areas").font(.system(size: 14, weight: .semibold))
                if let r = region, !model.isStill {
                    Text("\(timecode(r.start)) – \(timecode(r.end))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dim)
                }
                Spacer()
                Text("Drag to add a box · drag a box to move it, its corners to resize")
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
            HStack {
                Button(model.isStill ? "Remove All" : "Remove Region", role: .destructive) {
                    model.editingBlur = nil
                    model.removeRegion(.blur, index)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 640)
        .background(Theme.panel)
        .task {
            guard let r = region else { return }
            let t = model.currentTime >= r.start && model.currentTime < r.end ? model.currentTime : (r.start + r.end) / 2
            still = await model.stillFrame(at: t)
        }
    }

    private func canvas(size: CGSize) -> some View {
        let toView: (NormRect) -> CGRect = { r in
            CGRect(x: r.x * size.width, y: r.y * size.height, width: r.w * size.width, height: r.h * size.height)
        }
        return ZStack(alignment: .topLeading) {
            Theme.canvas
            if let still {
                Image(decorative: still, scale: 1).resizable()
                // Live preview of the blur inside the boxes.
                Image(decorative: still, scale: 1).resizable()
                    .blur(radius: max(4, size.width * 0.012))
                    .mask(alignment: .topLeading) {
                        ZStack(alignment: .topLeading) {
                            ForEach(Array((rects + (drawing.map { [$0] } ?? [])).enumerated()), id: \.offset) { _, r in
                                let v = toView(r)
                                Rectangle().frame(width: v.width, height: v.height).offset(x: v.minX, y: v.minY)
                            }
                        }
                        .frame(width: size.width, height: size.height, alignment: .topLeading)
                    }
            } else {
                ProgressView().controlSize(.small).frame(width: size.width, height: size.height)
            }

            // Drag on empty space to draw a new box.
            Color.white.opacity(0.001)
                .gesture(DragGesture(minimumDistance: 3).onChanged { v in
                    drawing = norm(from: v.startLocation, to: v.location, size)
                }.onEnded { v in
                    let r = norm(from: v.startLocation, to: v.location, size)
                    drawing = nil
                    if r.w > 0.01 && r.h > 0.01 { model.setBlurRects(index, rects + [r]) }
                })

            ForEach(Array(rects.enumerated()), id: \.offset) { i, r in
                box(i, r, toView(r), size)
            }
            if let d = drawing {
                let v = toView(d)
                Rectangle().strokeBorder(Color.white, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .frame(width: v.width, height: v.height).offset(x: v.minX, y: v.minY)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func box(_ i: Int, _ r: NormRect, _ v: CGRect, _ size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Rectangle().strokeBorder(Color.white, lineWidth: 1.5)
                .background(Color.white.opacity(0.06))
                .frame(width: v.width, height: v.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let s = dragStart ?? r
                    if dragStart == nil { dragStart = r }
                    var n = s
                    n.x += g.translation.width / size.width
                    n.y += g.translation.height / size.height
                    update(i, n)
                }.onEnded { _ in dragStart = nil })
            ForEach(0..<4, id: \.self) { corner in
                let cx = corner % 2 == 0 ? 0 : v.width, cy = corner < 2 ? 0 : v.height
                Circle().fill(Color.white).frame(width: 10, height: 10)
                    .shadow(radius: 1)
                    .offset(x: cx - 5, y: cy - 5)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                        let s = dragStart ?? r
                        if dragStart == nil { dragStart = r }
                        let dx = g.translation.width / size.width, dy = g.translation.height / size.height
                        var x0 = s.x, y0 = s.y, x1 = s.x + s.w, y1 = s.y + s.h
                        if corner % 2 == 0 { x0 += dx } else { x1 += dx }
                        if corner < 2 { y0 += dy } else { y1 += dy }
                        update(i, NormRect(x: min(x0, x1), y: min(y0, y1), w: abs(x1 - x0), h: abs(y1 - y0)))
                    }.onEnded { _ in dragStart = nil })
            }
            Button {
                var all = rects
                if all.indices.contains(i) { all.remove(at: i) }
                model.setBlurRects(index, all)
            } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                    .foregroundStyle(.white, .black.opacity(0.65))
            }
            .buttonStyle(.plain)
            .offset(x: v.width - 8, y: -22)
            .help("Remove this box")
        }
        .offset(x: v.minX, y: v.minY)
    }

    private func update(_ i: Int, _ r: NormRect) {
        var all = rects
        guard all.indices.contains(i) else { return }
        all[i] = r.clamped
        model.setBlurRects(index, all)
    }

    private func norm(from a: CGPoint, to b: CGPoint, _ size: CGSize) -> NormRect {
        let x0 = min(max(min(a.x, b.x) / size.width, 0), 1), x1 = min(max(max(a.x, b.x) / size.width, 0), 1)
        let y0 = min(max(min(a.y, b.y) / size.height, 0), 1), y1 = min(max(max(a.y, b.y) / size.height, 0), 1)
        return NormRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
    }
}
