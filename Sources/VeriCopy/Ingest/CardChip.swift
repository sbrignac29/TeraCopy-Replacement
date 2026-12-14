import AppKit
import SwiftUI
import VeriCopyCore

/// A card slot on the board: name, status, the card's line, and a bar with one segment per
/// drive. Empty slots show a dashed outline and accept a card dropped from the sidebar.
struct CardChip: View {
    let project: IngestProject
    let slot: CardSlot
    let live: LiveLegs
    let isSuggested: Bool

    @EnvironmentObject private var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @State private var showsInspector = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    /// A chosen folder is being read before it goes on the slot.
    @State private var addingFolder = false

    static let size = CGSize(width: 240, height: 64)

    var body: some View {
        Group {
            if slot.card == nil {
                emptySlot
            } else {
                Button { showsInspector.toggle() } label: { filledChip }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Remove Card…", role: .destructive) { coordinator.slotToClear = slot.id }
                    }
                    .popover(isPresented: $showsInspector, arrowEdge: .trailing) {
                        CardInspector(slotID: slot.id, queue: queue)
                    }
            }
        }
        .onChange(of: coordinator.slotToClear) { _, clearing in
            // The question opens over the window, so the popover gets out of its way.
            if clearing == slot.id { showsInspector = false }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .anchorPreference(key: BoardNodeKey.self, value: .bounds) { [BoardNode.slot(slot.id): $0] }
    }

    // MARK: Filled

    private var filledChip: some View {
        let status = coordinator.chipStatus(project: project, slot: slot, live: live)
        let visuals = slot.legs.map { coordinator.visual(of: $0, live: live) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(slot.label)
                    .font(.headline)
                if project.rereadsCard, let check = slot.cardCheck {
                    CardCheckBadge(check: check)
                }
                Spacer(minLength: 6)
                if status.isWarning {
                    WarningSymbol().font(.caption)
                } else if let symbol = status.symbol {
                    Image(systemName: symbol)
                        .font(.caption)
                        .foregroundStyle(status.color)
                        .accessibilityHidden(true)
                }
                Text(status.text)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(status.color == StatusColor.inactive ? AnyShapeStyle(.secondary) : AnyShapeStyle(status.color))
                    .lineLimit(1)
            }
            Text(cardLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            LegBar(visuals: visuals)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .leading)
        .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(status.color.opacity(status.color == StatusColor.inactive ? 0.35 : 0.9),
                          lineWidth: status.color == StatusColor.inactive ? 1 : 1.5))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        // One element for VoiceOver: "A002, Backup 1 copying, 64 percent".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(visuals: visuals, status: status))
        .accessibilityAddTraits(.isButton)
    }

    /// "EOS_DIGITAL · 178 GB", after the reel name when the card has one
    private var cardLine: String {
        guard let card = slot.card else { return "" }
        var parts = [card.volumeName, byteText(card.usedBytes)]
        if let reel = card.reelName {
            // Some cameras name the volume after the reel; say it once.
            if card.volumeName.caseInsensitiveCompare(reel) == .orderedSame { parts.removeFirst() }
            parts.insert(reel, at: 0)
        }
        return parts.joined(separator: " · ")
    }

    private func accessibilityText(visuals: [LegVisual], status: ChipStatus) -> String {
        let name = slot.card?.reelName.map { "\(slot.label), reel \($0)" } ?? slot.label
        if let index = visuals.firstIndex(where: \.isActive),
           let role = project.destination(slot.legs[index].destinationID)?.role {
            return "\(name), \(role.title) \(visuals[index].phrase)"
        }
        return "\(name), \(status.text)"
    }

    // MARK: Empty

    private var emptySlot: some View {
        HStack(spacing: 8) {
            Text(slot.label)
                .font(.headline)
                .foregroundStyle(.secondary)
            if addingFolder {
                ProgressView().controlSize(.small)
                Text("Reading folder…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(isSuggested ? "Insert a card · suggested" : "Insert a card")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: chooseFolder) {
                Image(systemName: "folder.badge.plus")
            }
            .buttonStyle(.borderless)
            .disabled(addingFolder)
            .help("Add a folder to \(slot.label): a card that isn't in the readers list, or files already copied off one")
            .accessibilityLabel("Add Folder to \(slot.label)")
        }
        .padding(.horizontal, 12)
        .frame(width: Self.size.width, height: Self.size.height)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Add Folder…", action: chooseFolder)
                .disabled(addingFolder)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSuggested ? Color.accentColor : Color.secondary.opacity(0.5),
                              style: StrokeStyle(lineWidth: isSuggested ? 1.5 : 1, dash: [5, 4]))
                .opacity(isSuggested && pulse ? 0.35 : 1)
        )
        .acceptsCardDrop(slotID: slot.id, when: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(slot.label), empty slot\(isSuggested ? ", suggested for the inserted card" : "")")
        .onAppear { startPulse() }
        .onChange(of: isSuggested) { _, _ in startPulse() }
    }

    /// Picks a folder (or a whole volume) to copy as this slot's card, for a card the
    /// readers list doesn't show. The folder is read off the main thread, since a plain
    /// folder's size means walking it.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add to \(slot.label)"
        panel.message = "Choose a card, or a folder holding what was on one. Everything in it is copied as \(slot.label)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let slotID = slot.id
        addingFolder = true
        Task { @MainActor in
            let card = await Task.detached(priority: .userInitiated) { DetectedCard.chosenFolder(url) }.value
            addingFolder = false
            if let problem = coordinator.assignFolder(card, toSlot: slotID) {
                queue.alertMessage = problem
            }
        }
    }

    /// The suggested slot breathes, unless Reduce Motion is on.
    private func startPulse() {
        guard isSuggested, !reduceMotion else {
            pulse = false
            return
        }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
    }
}

/// One segment per drive, in order: green verified, blue copying (filled to progress),
/// orange verifying, red failed, grey queued or not started, hatched when held.
struct LegBar: View {
    let visuals: [LegVisual]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(visuals.enumerated()), id: \.offset) { _, visual in
                segment(visual)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func segment(_ visual: LegVisual) -> some View {
        let shape = RoundedRectangle(cornerRadius: 2)
        switch visual {
        case .verified, .failed:
            shape.fill(visual.color)
        case .copying(let f), .verifying(let f):
            shape.fill(Color.secondary.opacity(0.25))
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        shape.fill(visual.color).frame(width: max(3, geo.size.width * f))
                    }
                }
                .clipShape(shape)
        case .held:
            shape.fill(Color.secondary.opacity(0.2))
                .overlay(Hatch(spacing: 4).stroke(Color.secondary.opacity(0.7), lineWidth: 1))
                .clipShape(shape)
        case .queued, .waiting, .idle:
            shape.fill(Color.secondary.opacity(0.3))
        }
    }
}

/// Diagonal lines, for held legs and space a project has only planned to use.
struct Hatch: Shape {
    var spacing: CGFloat = 5

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

/// The small mark on a chip for the card's second read. A symbol for each outcome, so it
/// never depends on colour.
struct CardCheckBadge: View {
    let check: CardCheck

    var body: some View {
        let (symbol, color, words) = look
        Image(systemName: symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .help(words)
            .accessibilityLabel(words)
    }

    private var look: (String, Color, String) {
        if !check.failures.isEmpty {
            return (failureSymbolName, StatusColor.failed, "Card re-read: \(check.failures.count) read differently")
        }
        switch check.state {
        case .verified:
            return ("checkmark.circle", StatusColor.verified, "Card re-read: all \(check.matched.formatted()) match")
        case .running:
            return ("arrow.triangle.2.circlepath", StatusColor.verifying, "Reading the card a second time")
        case .queued:
            return ("arrow.triangle.2.circlepath", StatusColor.inactive, "Card re-read queued")
        default:
            return ("arrow.triangle.2.circlepath", StatusColor.inactive, "Card re-read not finished")
        }
    }
}
