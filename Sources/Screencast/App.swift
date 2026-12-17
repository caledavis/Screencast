import SwiftUI
import AppKit

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--analyze"), i + 2 < args.count {
            Task.detached {
                do {
                    try await SelfTest.analyze(recording: URL(fileURLWithPath: args[i + 1]),
                                               outputDir: URL(fileURLWithPath: args[i + 2]))
                    exit(0)
                } catch {
                    print("ANALYZE FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--frame"), i + 3 < args.count {
            Task.detached {
                do {
                    try await SelfTest.frame(recording: URL(fileURLWithPath: args[i + 1]), at: Double(args[i + 2]) ?? 0,
                                             to: URL(fileURLWithPath: args[i + 3]), overrides: Array(args[(i + 4)...]))
                    exit(0)
                } catch {
                    print("FRAME FAILED: \(error)")
                    exit(1)
                }
            }
        }
        if let i = args.firstIndex(of: "--export"), i + 3 < args.count {
            Task.detached {
                do {
                    try await SelfTest.export(recording: URL(fileURLWithPath: args[i + 1]), preset: args[i + 2],
                                              to: URL(fileURLWithPath: args[i + 3]), overrides: Array(args[(i + 4)...]))
                    exit(0)
                } catch {
                    print("EXPORT FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--popups"), i + 1 < args.count {
            Task.detached {
                do {
                    let folder = RecordingFolder(url: URL(fileURLWithPath: args[i + 1]))
                    let t0 = Date()
                    let log = folder.loadInput()
                    var popups = try await PopupDetector.detect(video: folder.video,
                                                                inputs: log.clicks.map(\.t) + log.keys.map(\.t))
                    if let meta = folder.loadMeta() { popups = folder.detectedPopups(popups, meta: meta) }
                    for p in popups {
                        print(String(format: "popup %6.2f–%6.2f  x %.2f y %.2f w %.2f h %.2f",
                                     p.start, p.end, p.rect.x, p.rect.y, p.rect.w, p.rect.h))
                    }
                    print(String(format: "%d popups in %.1f s", popups.count, Date().timeIntervalSince(t0)))
                    folder.savePopups(popups)
                    exit(0)
                } catch {
                    print("POPUPS FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--smooth"), i + 1 < args.count {
            Task.detached {
                do {
                    try await SelfTest.smooth(recording: URL(fileURLWithPath: args[i + 1]))
                    exit(0)
                } catch {
                    print("SMOOTH FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--bench"), i + 1 < args.count {
            Task.detached {
                do {
                    try await SelfTest.bench(recording: URL(fileURLWithPath: args[i + 1]), overrides: Array(args[(i + 2)...]))
                    exit(0)
                } catch {
                    print("BENCH FAILED: \(error)")
                    exit(1)
                }
            }
        }
        if let i = args.firstIndex(of: "--selftest") {
            let out = i + 1 < args.count
                ? URL(fileURLWithPath: args[i + 1])
                : FileManager.default.temporaryDirectory.appendingPathComponent("screencast-selftest")
            Task.detached {
                do {
                    try await SelfTest.run(outputDir: out)
                    exit(0)
                } catch {
                    print("SELFTEST FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
        ScreencastApp.main()
    }
}

struct ScreencastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var sources = SourceStore()
    @StateObject private var session = SessionController()

    var body: some Scene {
        Window("Screencast", id: "main") {
            ContentView()
                .environmentObject(sources)
                .environmentObject(session)
                .preferredColorScheme(.dark)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1200, height: 820)
        .windowToolbarStyle(.unifiedCompact)

        WindowGroup("Editor", id: "editor", for: URL.self) { $url in
            if let url {
                EditorWindow(url: url)
                    .environmentObject(session)
                    .preferredColorScheme(.dark)
                    .frame(minWidth: 980, minHeight: 620)
            }
        }
        .defaultSize(width: 1380, height: 860)
        .windowToolbarStyle(.unified)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Always dark, like Apple's Pro apps (also applies to the HUD and countdown panels).
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct ContentView: View {
    @EnvironmentObject private var session: SessionController
    @Environment(\.openWindow) private var openWindow
    @AppStorage("mainTab") private var tab = 0

    var body: some View {
        Group {
            if tab == 0 { RecordView() } else { LibraryView() }
        }
        .background(Theme.window)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $tab) {
                    Label("Record", systemImage: "record.circle").tag(0)
                    Label("Library", systemImage: "film.stack").tag(1)
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleOnly)
                .frame(width: 200)
            }
            if tab == 1 {
                ToolbarItem(placement: .primaryAction) {
                    Button { NSWorkspace.shared.open(Library.root) } label: { Image(systemName: "folder") }
                        .help("Open recordings folder")
                }
            }
        }
        .onAppear {
            session.openEditor = { url in openWindow(id: "editor", value: url) }
            // `--edit <recording folder>` opens a recording straight into the editor.
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--edit"), i + 1 < args.count {
                openWindow(id: "editor", value: URL(fileURLWithPath: args[i + 1]))
            }
        }
    }
}
