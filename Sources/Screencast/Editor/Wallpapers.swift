import AppKit
import ImageIO
import SwiftUI

/// macOS wallpapers available locally at full resolution.
struct Wallpaper: Identifiable, Hashable {
    let url: URL
    let name: String
    var id: String { url.path }
}

enum WallpaperLibrary {
    static let all: [Wallpaper] = {
        let fm = FileManager.default
        var found: [Wallpaper] = []
        let defaultURL = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
        if fm.fileExists(atPath: defaultURL.path) {
            found.append(Wallpaper(url: defaultURL, name: "macOS"))
        }
        let dirs = [
            URL(fileURLWithPath: "/System/Library/Desktop Pictures"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.mobileAssetDesktop"),
        ]
        for dir in dirs {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in files where ["heic", "jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) {
                found.append(Wallpaper(url: url, name: url.deletingPathExtension().lastPathComponent))
            }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.name).inserted }
    }()

    static func contains(path: String?) -> Bool {
        guard let path else { return false }
        return all.contains { $0.url.path == path }
    }

    /// Downsampled decode (wallpapers are often 6K+), used for both thumbnails and rendering.
    static func image(at url: URL, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

private final class ThumbCache {
    static let shared = NSCache<NSString, CGImage>()
}

struct WallpaperThumb: View {
    let wallpaper: Wallpaper
    let selected: Bool
    @ViewState private var image: CGImage?

    var body: some View {
        ZStack {
            Theme.raised
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            }
        }
        .frame(height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.white : Theme.stroke, lineWidth: selected ? 2 : 1))
        .contentShape(Rectangle())
        .help(wallpaper.name)
        .task(id: wallpaper.id) {
            let key = wallpaper.id as NSString
            if let cached = ThumbCache.shared.object(forKey: key) { image = cached; return }
            let url = wallpaper.url
            let img = await Task.detached(priority: .userInitiated) { WallpaperLibrary.image(at: url, maxPixels: 240) }.value
            if let img { ThumbCache.shared.setObject(img, forKey: key) }
            image = img
        }
    }
}
