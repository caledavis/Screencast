import SwiftUI

/// Where the recording sits inside a player view of `size` (the video fitted in, then the
/// recording inside its padding), or nil before the recording has loaded.
@MainActor
func playerContentRect(_ model: EditorModel, in size: CGSize) -> CGRect? {
    guard let meta = model.meta else { return nil }
    let out = Layout.outputSize(meta: meta, settings: model.settings)
    let k = min(size.width / out.width, size.height / out.height)
    let video = CGRect(x: (size.width - out.width * k) / 2, y: (size.height - out.height * k) / 2,
                       width: out.width * k, height: out.height * k)
    let cr = FrameRenderer.contentRect(output: out, source: meta.contentPixelSize,
                                       padding: model.settings.padding)
    return CGRect(x: video.minX + cr.minX * k, y: video.minY + cr.minY * k, width: cr.width * k, height: cr.height * k)
}

/// Over the (zoomed-out) player while a Highlight is selected, or while marking highlights:
/// drag on empty space to draw the oval to circle, drag the oval to move it, drag its corners
/// to resize. Marking, a new oval goes to the highlight at the playhead (or a new one there).
/// A highlight has no oval until one is drawn.
struct HighlightOverlay: View {
    @ObservedObject var model: EditorModel
    /// The highlight being edited (when marking: the one at the playhead, if any).
    let index: Int?
    var marking = false
    @ViewState private var drawing: NormRect?
    @ViewState private var dragStart: NormRect?

    private var highlight: Highlight? {
        guard let index, model.settings.highlights.indices.contains(index) else { return nil }
        return model.settings.highlights[index]
    }

    var body: some View {
        GeometryReader { geo in
            if let content = playerContentRect(model, in: geo.size) {
                let toView: (NormRect) -> CGRect = { r in
                    CGRect(x: content.minX + r.x * content.width, y: content.minY + r.y * content.height,
                           width: r.w * content.width, height: r.h * content.height)
                }
                ZStack(alignment: .topLeading) {
                    // Drag on empty space: draw an oval (replacing this highlight's).
                    Color.white.opacity(0.001)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 3)
                            .onChanged { g in drawing = norm(g.startLocation, g.location, content) }
                            .onEnded { g in
                                let r = norm(g.startLocation, g.location, content)
                                drawing = nil
                                guard r.w > 0.01 && r.h > 0.01 else { return }
                                if marking { model.markHighlight(r) } else if let index { model.setHighlightRect(index, r) }
                            })
                        .onHover { inside in
                            if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                        }

                    if let d = drawing {
                        let v = toView(d)
                        Ellipse().stroke(Color.white, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            .frame(width: v.width, height: v.height).offset(x: v.minX, y: v.minY)
                            .allowsHitTesting(false)
                    } else if let r = highlight?.rect {
                        oval(r, toView(r), content)
                    }

                    Text(hint)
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

    private var hint: String {
        if marking { return "Drag an oval around what to highlight at the playhead · Space plays · H when done" }
        if highlight?.rect == nil { return "Drag an oval around what to highlight · Esc when done" }
        return "Drag an oval around what to highlight · drag it to move, corners to resize · Esc when done"
    }

    /// The current oval, with its box's corners as resize handles.
    private func oval(_ r: NormRect, _ v: CGRect, _ content: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            Rectangle().strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .frame(width: v.width, height: v.height)
                .allowsHitTesting(false)
            Ellipse().stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .background(Ellipse().fill(Color.white.opacity(0.06)))
                .frame(width: v.width, height: v.height)
                .contentShape(Ellipse())
                .onHover { inside in
                    if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                }
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let s = dragStart ?? r
                    if dragStart == nil { dragStart = r }
                    var n = s
                    n.x += g.translation.width / content.width
                    n.y += g.translation.height / content.height
                    if let index { model.setHighlightRect(index, n) }
                }.onEnded { _ in dragStart = nil })
            ForEach(0..<4, id: \.self) { corner in
                let cx = corner % 2 == 0 ? 0 : v.width, cy = corner < 2 ? 0 : v.height
                Circle().fill(Color.white).frame(width: 10, height: 10)
                    .shadow(radius: 1)
                    .offset(x: cx - 5, y: cy - 5)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                        let s = dragStart ?? r
                        if dragStart == nil { dragStart = r }
                        let dx = g.translation.width / content.width, dy = g.translation.height / content.height
                        var x0 = s.x, y0 = s.y, x1 = s.x + s.w, y1 = s.y + s.h
                        if corner % 2 == 0 { x0 += dx } else { x1 += dx }
                        if corner < 2 { y0 += dy } else { y1 += dy }
                        if let index {
                            model.setHighlightRect(index, NormRect(x: min(x0, x1), y: min(y0, y1), w: abs(x1 - x0), h: abs(y1 - y0)))
                        }
                    }.onEnded { _ in dragStart = nil })
            }
        }
        .offset(x: v.minX, y: v.minY)
    }

    private func norm(_ a: CGPoint, _ b: CGPoint, _ content: CGRect) -> NormRect {
        func nx(_ x: CGFloat) -> Double { min(max((x - content.minX) / content.width, 0), 1) }
        func ny(_ y: CGFloat) -> Double { min(max((y - content.minY) / content.height, 0), 1) }
        let x0 = nx(min(a.x, b.x)), x1 = nx(max(a.x, b.x)), y0 = ny(min(a.y, b.y)), y1 = ny(max(a.y, b.y))
        return NormRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
    }
}
