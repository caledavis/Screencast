import SwiftUI

/// Sheet for making or editing a saved background gradient: a name and two colours (top
/// left, bottom right), with a preview.
struct GradientEditor: View {
    @ViewState private var gradient: CustomGradient
    let isNew: Bool
    let onSave: (CustomGradient) -> Void
    @Environment(\.dismiss) private var dismiss

    init(gradient: CustomGradient, isNew: Bool, onSave: @escaping (CustomGradient) -> Void) {
        _gradient = ViewState(wrappedValue: gradient)
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Gradient" : "Edit Gradient").font(.system(size: 14, weight: .semibold))
            RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [gradient.a.color, gradient.b.color],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    // A stand-in window, to judge the background behind a recording.
                    RoundedRectangle(cornerRadius: 6).fill(Color.white)
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                        .padding(.horizontal, 44).padding(.vertical, 26)
                }
                .frame(height: 170)
            HStack(spacing: 18) {
                colour("Top left", \.a)
                Button {
                    let a = gradient.a
                    gradient.a = gradient.b
                    gradient.b = a
                } label: { Image(systemName: "arrow.left.arrow.right") }
                .buttonStyle(IconButtonStyle())
                .help("Swap the colours")
                colour("Bottom right", \.b)
            }
            TextField("Name", text: $gradient.name)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Save Gradient" : "Save") {
                    var g = gradient
                    g.name = g.name.trimmingCharacters(in: .whitespaces).isEmpty ? "My Gradient" : g.name
                    onSave(g)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 380)
        .background(Theme.panel)
    }

    private func colour(_ label: String, _ kp: WritableKeyPath<CustomGradient, RGBA>) -> some View {
        HStack(spacing: 8) {
            ColorPicker("", selection: Binding(get: { gradient[keyPath: kp].color },
                                               set: { gradient[keyPath: kp] = RGBA($0) }), supportsOpacity: false)
                .labelsHidden()
            Text(label).font(.system(size: 12)).foregroundStyle(Theme.dim)
        }
    }
}
