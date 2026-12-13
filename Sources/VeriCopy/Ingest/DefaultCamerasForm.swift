import SwiftUI

/// Settings ▸ Cameras: the cameras a new Visual Ingest project starts with. Projects already
/// set up keep their own cameras; this only fills in the New Project sheet.
struct DefaultCamerasForm: View {
    @State private var cameras = DefaultCamera.load()

    var body: some View {
        Form {
            Section {
                ForEach($cameras) { $camera in
                    HStack(spacing: 8) {
                        Toggle("Include \(camera.label) in new projects", isOn: $camera.isIncluded)
                            .help("Add this camera to every new project")
                        TextField("Label", text: $camera.label, prompt: Text("A-cam"))
                            .frame(width: 70)
                        TextField("Model", text: $camera.model, prompt: Text("Model (optional)"))
                        TextField("Prefix", text: $camera.prefix, prompt: Text("A"))
                            .frame(width: 34)
                            .help("Card names start with this: A001, A002…")
                        Text("\(camera.cards) card\(camera.cards == 1 ? "" : "s")")
                            .monospacedDigit()
                            .frame(width: 50, alignment: .trailing)
                        Stepper("Cards for \(camera.label)", value: $camera.cards, in: 1...99)
                            .fixedSize()
                        Button {
                            cameras.removeAll { $0.id == camera.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(camera.label)")
                    }
                    .labelsHidden()
                }
                HStack {
                    Button("+ Add Camera") { addCamera() }
                        .buttonStyle(.link)
                    Spacer()
                    Button("Restore A, B, C and Drone") { cameras = DefaultCamera.starters }
                        .buttonStyle(.link)
                }
            } header: {
                Text("Default cameras")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let problem {
                        Label { Text(problem) } icon: { WarningSymbol() }
                    }
                    Text("Cameras switched on are added to every new project. In the New Project sheet, "
                         + "+ Add Camera offers the rest in this order. Projects you've already set up "
                         + "keep their own cameras.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: cameras) { _, new in DefaultCamera.save(new) }
    }

    /// Same rules as the New Project sheet, so a default never starts a project in a bad state.
    private var problem: String? {
        if cameras.contains(where: { $0.label.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Every camera needs a label."
        }
        let prefixes = cameras.map { $0.prefix.trimmingCharacters(in: .whitespaces).uppercased() }
        if prefixes.contains(where: \.isEmpty) { return "Every camera needs a card prefix." }
        if Set(prefixes).count != prefixes.count { return "Each camera needs its own prefix, so card names never repeat." }
        return nil
    }

    private func addCamera() {
        let used = Set(cameras.map { $0.prefix.uppercased() })
        let letter = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init).first { !used.contains($0) } ?? "X"
        cameras.append(DefaultCamera(label: "\(letter)-cam", prefix: letter))
    }
}
