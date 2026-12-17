import Foundation

/// The user's saved background gradients, shared by every recording (kept in the app's
/// preferences). Starts with a Magnolia gradient: the crimson-to-wine of Magnolia's icon,
/// deepened so its white window stands out.
@MainActor
final class GradientLibrary: ObservableObject {
    static let shared = GradientLibrary()

    @Published private(set) var gradients: [CustomGradient] = []
    private let key = "customGradients"
    private let seededKey = "customGradientsSeeded"

    static let magnolia = CustomGradient(
        id: UUID(uuidString: "6D2A4C1E-4E2B-4F7A-9C1D-3B8E5A0F7C21")!,
        name: "Magnolia",
        a: RGBA(r: 0x7A / 255, g: 0x16 / 255, b: 0x28 / 255),    // deep wine
        b: RGBA(r: 0xD2 / 255, g: 0x3E / 255, b: 0x55 / 255))    // Magnolia crimson

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode([CustomGradient].self, from: data) {
            gradients = saved
        }
        if !defaults.bool(forKey: seededKey) {
            if !gradients.contains(where: { $0.id == Self.magnolia.id }) { gradients.insert(Self.magnolia, at: 0) }
            defaults.set(true, forKey: seededKey)
            persist()
        }
    }

    /// Adds `g`, or replaces the saved one with the same id.
    func save(_ g: CustomGradient) {
        if let i = gradients.firstIndex(where: { $0.id == g.id }) { gradients[i] = g } else { gradients.append(g) }
        persist()
    }

    func delete(_ id: UUID) {
        gradients.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(gradients) { UserDefaults.standard.set(data, forKey: key) }
    }
}
