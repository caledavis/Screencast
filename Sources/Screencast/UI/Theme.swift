import SwiftUI
import AVFoundation
import ImageIO

/// Dark "Pro app" palette and shared controls.
enum Theme {
    static let canvas = Color(red: 0.055, green: 0.055, blue: 0.063)    // video stage
    static let window = Color(red: 0.090, green: 0.090, blue: 0.098)    // main background
    static let panel = Color(red: 0.122, green: 0.122, blue: 0.133)     // sidebars / inspector
    static let raised = Color(red: 0.170, green: 0.170, blue: 0.185)    // controls, cards
    static let hover = Color(red: 0.215, green: 0.215, blue: 0.232)
    static let stroke = Color.white.opacity(0.07)
    static let text = Color.white.opacity(0.92)
    static let dim = Color.white.opacity(0.52)
    static let faint = Color.white.opacity(0.30)
    static let trim = Color(red: 1.0, green: 0.80, blue: 0.16)          // in/out range
    static let record = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let playhead = Color(red: 1.0, green: 0.30, blue: 0.25)
}

func timecode(_ t: Double, fps: Int = 60) -> String {
    let total = max(0, t)
    let m = Int(total) / 60, s = Int(total) % 60
    let f = Int((total - total.rounded(.down)) * Double(fps))
    return String(format: "%02d:%02d:%02d", m, s, f)
}

// MARK: - Sections

struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(Theme.dim)
    }
}

/// Inspector block: uppercase header, compact rows, hairline separator.
struct InspectorSection<Content: View>: View {
    let title: String
    /// Non-nil when something in the section differs from its default.
    var reset: (() -> Void)? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionHeader(title: title)
                Spacer()
                if let reset {
                    Button(action: reset) {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.dim)
                    .help("Reset \(title.lowercased()) settings to their defaults")
                }
            }
            .frame(height: 14)
            content
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }
}

struct InspectorRow<Content: View>: View {
    let label: String
    let reset: (() -> Void)?
    @ViewBuilder var content: Content

    init(_ label: String, reset: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.label = label
        self.reset = reset
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.dim)
                .frame(width: 74, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            ResetButton(action: reset, name: label)
        }
        .frame(minHeight: 22)
    }
}

/// Small ↺ shown at the end of a row when the setting differs from its default
/// (space is always reserved, so rows don't shift when it appears).
struct ResetButton: View {
    let action: (() -> Void)?
    var name = ""

    var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help(name.isEmpty ? "Reset to default" : "Reset \(name.lowercased()) to default")
            } else {
                Color.clear
            }
        }
        .frame(width: 14)
    }
}

/// Panel used on the record screen.
struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
    }
}

// MARK: - Controls

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var format: String
    var scale: Double
    var reset: (() -> Void)?

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String? = nil, scale: Double = 1,
         reset: (() -> Void)? = nil) {
        self.title = title
        self.reset = reset
        _value = value
        self.range = range
        self.scale = scale
        self.format = format ?? (range.upperBound > 10 ? "%.0f" : "%.2f")
    }

    var body: some View {
        InspectorRow(title, reset: reset) {
            HStack(spacing: 8) {
                Slider(value: $value, in: range)
                    .controlSize(.mini)
                Text(String(format: format, value * scale))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.dim)
                    .frame(width: 36, alignment: .trailing)
            }
        }
    }
}

/// Small rounded "chip" button, optionally highlighted.
struct ChipStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, selected: selected)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        let selected: Bool
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(selected ? Color.white : Theme.text)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? Color.accentColor.opacity(0.85)
                              : configuration.isPressed ? Theme.hover.opacity(1.3)
                              : hovering ? Theme.hover : Theme.raised)
                )
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.stroke))
                .onHover { hovering = $0 }
        }
    }
}

/// Large red record button.
struct RecordButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .frame(height: 36)
            .background(Capsule().fill(Theme.record.opacity(configuration.isPressed ? 0.75 : 1)))
            .shadow(color: Theme.record.opacity(0.35), radius: 10, y: 2)
    }
}

/// Square icon button used in transport bars.
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.text)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: 6).fill(configuration.isPressed ? Theme.hover : Color.clear))
            .contentShape(Rectangle())
    }
}

// MARK: - Thumbnails

/// First-frame-ish thumbnail of a recording (or a screenshot, for a `.png`).
struct VideoThumbnail: View {
    let url: URL
    @ViewState private var image: CGImage?

    var body: some View {
        ZStack {
            Theme.canvas
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(8)
            } else {
                Image(systemName: "film").font(.title2).foregroundStyle(Theme.faint)
            }
        }
        .task(id: url) {
            if url.pathExtension == "png" {
                // A screenshot: a downsampled copy of the image itself.
                let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: 520]
                image = CGImageSourceCreateWithURL(url as CFURL, nil)
                    .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, opts as CFDictionary) }
                return
            }
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.maximumSize = CGSize(width: 520, height: 520)
            image = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        }
    }
}
