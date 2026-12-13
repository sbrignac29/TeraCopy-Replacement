import SwiftUI
import VeriCopyCore

/// A destination drive on the board: glyph, name and role, capacity with this project's
/// share, and what the drive is doing.
struct DriveTile: View {
    let project: IngestProject
    let destination: IngestDestination
    let live: LiveLegs
    let height: CGFloat

    @ObservedObject private var coordinator = ProjectCoordinator.shared

    static let width: CGFloat = 200

    var body: some View {
        let connected = coordinator.isAvailable(destination)
        let space = coordinator.space(of: destination, in: project)
        let beingWritten = isBeingWritten
        let glow = writingLeg.map { $0.job.isVerificationPhase ? StatusColor.verifying : StatusColor.copying } ?? .clear

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: space.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                    .font(.title2)
                    .foregroundStyle(connected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(destination.role.badge)
                        .font(.caption2.weight(.bold))
                        .tracking(0.6)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        .foregroundStyle(.secondary)
                }
            }

            if connected {
                Text(kindLine(space))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                CapacityBar(space: space)
                Text(shareLine(space))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if space.tooSmall {
                    HStack(alignment: .top, spacing: 4) {
                        WarningSymbol().font(.caption)
                        Text("Not enough free space for the rest of this project.")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 4) {
                    WarningSymbol().font(.caption)
                    Text("Disconnected. Copies to this drive wait until you plug it in. Nothing else is held up.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Text(coordinator.driveStatus(destination, in: project, live: live))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(beingWritten ? AnyShapeStyle(glow) : AnyShapeStyle(.secondary))
                .lineLimit(2)
        }
        .padding(14)
        .frame(width: Self.width, height: height, alignment: .topLeading)
        .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            if connected {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(beingWritten ? glow.opacity(0.9) : Color.secondary.opacity(0.35),
                                  lineWidth: beingWritten ? 1.5 : 1)
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.secondary, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
        }
        // A soft glow while this drive is being written (or read back). Static, so it stays
        // under Reduce Motion.
        .shadow(color: beingWritten ? glow.opacity(0.45) : .clear, radius: 10)
        .anchorPreference(key: BoardNodeKey.self, value: .bounds) { [BoardNode.drive(destination.id): $0] }
        .accessibilityElement(children: .combine)
    }

    private var isBeingWritten: Bool { writingLeg != nil }

    /// The running copy to this drive, if there is one. Never more than one at a time.
    private var writingLeg: LiveLeg? {
        live.legs.first { running in project.allSlots.contains { $0.leg(for: destination.id)?.id == running.legID } }
    }

    /// "ExFAT · 4 TB · 1.2 TB free"
    private func kindLine(_ space: DriveSpace) -> String {
        var parts: [String] = []
        if let format = space.format { parts.append(format) }
        if let total = space.total { parts.append(byteText(total)) }
        if let free = space.free { parts.append("\(byteText(free)) free") }
        return parts.joined(separator: " · ")
    }

    /// "472 GB this project · 880 GB free after"
    private func shareLine(_ space: DriveSpace) -> String {
        guard space.projectTotal > 0 else { return "Nothing assigned yet" }
        var line = "\(byteText(space.projectTotal)) this project"
        if let after = space.freeAfter, after >= 0 { line += " · \(byteText(after)) free after" }
        return line
    }
}

/// Used space in grey, this project's copied share in light grey, and what is still to come
/// hatched, because it is only planned.
struct CapacityBar: View {
    let space: DriveSpace

    var body: some View {
        GeometryReader { geo in
            let total = Double(max(1, space.total ?? 1))
            let free = Double(max(0, space.free ?? 0))
            let used = max(0, total - free)
            let done = min(Double(space.projectDone), used)
            let remaining = min(Double(space.projectRemaining), free)
            let w = geo.size.width
            HStack(spacing: 0) {
                Rectangle().fill(Color.secondary.opacity(0.55))
                    .frame(width: w * (used - done) / total)
                Rectangle().fill(Color.secondary.opacity(0.3))
                    .frame(width: w * done / total)
                Rectangle().fill(Color.secondary.opacity(0.12))
                    .overlay(Hatch(spacing: 4).stroke(Color.secondary.opacity(0.6), lineWidth: 1))
                    .clipped()
                    .frame(width: w * remaining / total)
                Spacer(minLength: 0)
            }
            .background(Color.secondary.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}
