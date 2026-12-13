import SwiftUI
import VeriCopyCore

/// Shown above the board while an unassigned card is mounted. It suggests a slot but never
/// assigns one: only the buttons here, or dropping the card on a slot, do that.
struct CardDetectedBanner: View {
    let project: IngestProject
    @ObservedObject private var watcher = CardWatcher.shared
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let unassigned = watcher.unassignedCards
        if let card = unassigned.first {
            content(for: card, others: unassigned.count - 1)
        }
    }

    private func content(for card: DetectedCard, others: Int) -> some View {
        let mismatch = coordinator.cameraMismatch(for: card, in: project)
        let suggestion = coordinator.offeredSlot(for: card, in: project)
        let signature = CardDetection.signature(of: card.topLevelNames)
        let lookalike = signature.isEmpty ? nil : project.cameras.first { $0.signature == signature }
        let hasEmptySlot = project.allSlots.contains { $0.card == nil }

        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: "sdcard.fill")
                .font(.system(size: 26))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Card detected: \(card.name)")
                    .font(.headline)
                Text(Self.capacityLine(card))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(Self.foldersLine(card, lookalike: lookalike))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let mismatch {
                    Label { Text(mismatch.message) } icon: { WarningSymbol() }
                        .font(.callout)
                        .accessibilityElement(children: .combine)
                }
                if others > 0 {
                    Text("\(others) more card\(others == 1 ? "" : "s") waiting in the sidebar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            Button("Ignore") { watcher.ignore(card) }
                .help("Leave this card alone until it is inserted again")
            Menu("Assign to…") {
                // The camera its reel name points to comes first.
                let better = project.cameras.filter { $0.slots.contains { $0.id == mismatch?.betterSlot?.id } }
                ForEach(better + project.cameras.filter { camera in !better.contains { $0.id == camera.id } }) { camera in
                    let empty = camera.slots.filter { $0.card == nil }
                    if !empty.isEmpty {
                        Section(camera.label) {
                            ForEach(empty) { slot in
                                Button(slot.label) { coordinator.assign(card, toSlot: slot.id) }
                            }
                        }
                    }
                }
            }
            .fixedSize()
            .disabled(!hasEmptySlot)
            if let suggestion {
                Button(project.startOnAssign ? "Assign to \(suggestion.label) and Start" : "Assign to \(suggestion.label)") {
                    coordinator.assign(card, toSlot: suggestion.id)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.45)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Card detected: \(card.name)")
    }

    /// "ExFAT · 178 GB of 256 GB used"
    static func capacityLine(_ card: DetectedCard) -> String {
        var parts: [String] = []
        if let format = card.format { parts.append(format) }
        if let total = card.totalBytes {
            parts.append("\(byteText(card.usedBytes)) of \(byteText(total)) used")
        }
        return parts.isEmpty ? card.url.path : parts.joined(separator: " · ")
    }

    /// "Found DCIM, MISC · looks like A-cam"
    static func foldersLine(_ card: DetectedCard, lookalike: Camera?) -> String {
        let folders = card.cameraFolders.isEmpty ? card.topLevelNames : card.cameraFolders
        var line = "Found " + folders.joined(separator: ", ")
        if let reel = card.reelName { line += " · reel \(reel)" }
        if let lookalike { line += " · looks like \(lookalike.label)" }
        return line
    }
}

/// Lets an unassigned card from the sidebar be dropped on an empty slot.
struct CardDropTarget: ViewModifier {
    let slotID: UUID
    let accepts: Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: String.self) { ids, _ in
                guard accepts, let id = ids.first,
                      let card = CardWatcher.shared.card(withID: id) else { return false }
                // Refuses a destination drive and a card that already has a slot.
                return ProjectCoordinator.shared.assign(card, toSlot: slotID)
            } isTargeted: { targeted = accepts && $0 }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
    }
}

extension View {
    func acceptsCardDrop(slotID: UUID, when accepts: Bool) -> some View {
        modifier(CardDropTarget(slotID: slotID, accepts: accepts))
    }
}

// MARK: - Cards in readers

/// One mounted card in the sidebar. Unassigned cards can be dragged onto a slot.
struct ReaderCardRow: View {
    let card: DetectedCard
    @ObservedObject private var watcher = CardWatcher.shared
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let assigned = coordinator.assignedSlot(for: card)
        let ignored = watcher.ignoredIDs.contains(card.id)
        let status = assigned.map { coordinator.readerStatus(slotID: $0.slot.id) }

        let row = HStack(spacing: 8) {
            Circle()
                .fill(status?.color ?? StatusColor.inactive)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Image(systemName: "sdcard")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name)
                    .lineLimit(1)
                Text(line(assigned: assigned?.slot, status: status, ignored: ignored))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .contextMenu {
            if assigned == nil {
                if ignored {
                    Button("Stop Ignoring") { watcher.stopIgnoring(card) }
                } else {
                    Button("Ignore") { watcher.ignore(card) }
                }
            } else if let slot = assigned?.slot {
                Button("Eject") { coordinator.eject(slotID: slot.id) }
                    .disabled(!coordinator.canEject(slotID: slot.id))
                Divider()
                Button("Remove from \(slot.label)…", role: .destructive) { coordinator.slotToClear = slot.id }
            }
        }

        if assigned == nil && !ignored {
            row.draggable(card.id) {
                Label(card.name, systemImage: "sdcard")
                    .padding(6)
            }
        } else {
            row
        }
    }

    private func line(assigned: CardSlot?, status: ReaderStatus?, ignored: Bool) -> String {
        if let assigned, let status { return "\(assigned.label) · \(status.text)" }
        return ignored ? "Ignored" : "Not assigned · drag onto a slot"
    }
}

/// A short status for a card that is in a reader.
struct ReaderStatus {
    let text: String
    let color: Color
}

extension ProjectCoordinator {
    func readerStatus(slotID: UUID) -> ReaderStatus {
        guard let (project, _, slot) = context(ofSlot: slotID) else {
            return ReaderStatus(text: "assigned", color: StatusColor.inactive)
        }
        if isSafeToFormat(slotID: slotID) {
            return ReaderStatus(text: "safe to format", color: StatusColor.verified)
        }
        if let primary = slot.legs.first(where: { $0.destinationID == project.primary?.id }), primary.state.isFailed {
            return ReaderStatus(text: "keep inserted to retry", color: StatusColor.failed)
        }
        if isDoneReading(slotID: slotID) && canEject(slotID: slotID) {
            return ReaderStatus(text: "done reading, eject ok", color: StatusColor.verified)
        }
        if slot.legs.contains(where: { $0.state == .running }) {
            return ReaderStatus(text: "copying", color: StatusColor.copying)
        }
        if slot.legs.contains(where: { $0.state.isInFlight }) {
            return ReaderStatus(text: "queued", color: StatusColor.inactive)
        }
        return ReaderStatus(text: "assigned", color: StatusColor.inactive)
    }
}
