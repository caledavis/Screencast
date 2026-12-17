import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var session: SessionController
    @Environment(\.openWindow) private var openWindow
    @ViewState private var items: [(RecordingFolder, RecordingMeta)] = []
    /// Selected clips (folder URLs), and the clip a ⇧-click extends the selection from.
    @ViewState private var selection: Set<URL> = []
    @ViewState private var anchor: URL?
    @ViewState private var pendingTrash: [URL] = []
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack").font(.system(size: 34, weight: .light))
                    Text("No recordings or screenshots yet").font(.system(size: 14, weight: .semibold))
                    Text("Recordings are saved to ~/Movies/Screencast.").font(.system(size: 12))
                        .foregroundStyle(Theme.dim)
                }
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    selectionBar
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230, maximum: 320), spacing: 18)], spacing: 18) {
                            ForEach(items, id: \.0.url) { folder, meta in
                                RecordingCard(folder: folder, meta: meta,
                                              selected: selection.contains(folder.url),
                                              selectionCount: selection.count,
                                              click: { click(folder.url) },
                                              open: { openWindow(id: "editor", value: folder.url) },
                                              trash: { askToTrash(menuTarget: folder.url) })
                            }
                        }
                        .padding(20)
                    }
                    // Clicking the empty space between cards clears the selection.
                    .background(Color.clear.contentShape(Rectangle()).onTapGesture { clearSelection() })
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onDeleteCommand { askToTrash() }
                .onKeyPress(.escape) { clearSelection(); return .handled }
                .onKeyPress(characters: ["a"], phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    selectAll()
                    return .handled
                }
            }
        }
        .background(Theme.window)
        .onAppear(perform: reload)
        .onChange(of: session.libraryVersion) { reload() }
        .confirmationDialog(trashTitle, isPresented: Binding(get: { !pendingTrash.isEmpty },
                                                              set: { if !$0 { pendingTrash = [] } })) {
            Button("Move to Trash", role: .destructive) { trash(pendingTrash) }
            Button("Cancel", role: .cancel) { pendingTrash = [] }
        } message: {
            Text("You can restore them from the Trash in Finder.")
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            if selection.isEmpty {
                Text("\(items.count) item\(items.count == 1 ? "" : "s") · Click to select, ⌘- or ⇧-click for more, double-click to open")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.faint)
            } else {
                Text("\(selection.count) selected")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                Button("Deselect", action: clearSelection).buttonStyle(.link).font(.system(size: 11.5))
            }
            Spacer()
            Button("Select All", action: selectAll)
                .buttonStyle(ChipStyle())
                .disabled(selection.count == items.count)
            Button(role: .destructive) { askToTrash() } label: {
                Label("Delete", systemImage: "trash")
            }
            .buttonStyle(ChipStyle())
            .disabled(selection.isEmpty)
            .opacity(selection.isEmpty ? 0.45 : 1)
            .help("Move the selected clips to the Trash (⌫)")
        }
        .padding(.horizontal, 20)
        .frame(height: 40)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private var trashTitle: String {
        pendingTrash.count == 1 ? "Move this clip to the Trash?" : "Move \(pendingTrash.count) clips to the Trash?"
    }

    private func click(_ url: URL) {
        focused = true
        let mods = NSEvent.modifierFlags
        if mods.contains(.shift), let anchor, let a = index(of: anchor), let b = index(of: url) {
            let range = items[min(a, b)...max(a, b)].map(\.0.url)
            if mods.contains(.command) { selection.formUnion(range) } else { selection = Set(range) }
            return
        }
        if mods.contains(.command) {
            if selection.contains(url) { selection.remove(url) } else { selection.insert(url) }
        } else {
            selection = [url]
        }
        anchor = url
    }

    private func index(of url: URL) -> Int? { items.firstIndex { $0.0.url == url } }

    private func selectAll() {
        selection = Set(items.map(\.0.url))
        focused = true
    }

    private func clearSelection() {
        selection = []
        anchor = nil
    }

    /// From a card's menu: act on the whole selection if that card is part of it, else just that card.
    private func askToTrash(menuTarget: URL? = nil) {
        if let menuTarget, !selection.contains(menuTarget) {
            pendingTrash = [menuTarget]
        } else {
            pendingTrash = items.map(\.0.url).filter { selection.contains($0) }
        }
    }

    private func trash(_ urls: [URL]) {
        for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        selection.subtract(urls)
        if let a = anchor, urls.contains(a) { anchor = nil }
        pendingTrash = []
        reload()
    }

    private func reload() {
        items = Library.list()
        let present = Set(items.map(\.0.url))
        selection.formIntersection(present)
    }
}

private struct RecordingCard: View {
    let folder: RecordingFolder
    let meta: RecordingMeta
    let selected: Bool
    let selectionCount: Int
    let click: () -> Void
    let open: () -> Void
    let trash: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                VideoThumbnail(url: meta.isStill ? folder.image : folder.video)
                    .aspectRatio(16 / 10, contentMode: .fit)
                Text(meta.isStill ? "Still" : formatDuration(meta.duration))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    .padding(8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if hovering {
                    Image(systemName: meta.isStill ? "photo.circle.fill" : "play.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: meta.sourceKind == .window ? "macwindow" : "display")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.dim)
                    Text(meta.sourceName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                }
                Text("\(meta.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(Int(meta.contentPixelSize.width))×\(Int(meta.contentPixelSize.height))")
                    .font(.system(size: 11)).foregroundStyle(Theme.dim)
            }
            .padding(10)
        }
        .background(Theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(selected ? Color.accentColor : hovering ? Color.accentColor.opacity(0.6) : Theme.stroke,
                          lineWidth: selected ? 2.5 : hovering ? 1.5 : 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: open)
        .simultaneousGesture(TapGesture().onEnded(click))
        .contextMenu {
            Button("Open in Editor", action: open)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.url]) }
            Divider()
            Button(selected && selectionCount > 1 ? "Move \(selectionCount) Clips to Trash" : "Move to Trash",
                   role: .destructive, action: trash)
        }
    }
}
