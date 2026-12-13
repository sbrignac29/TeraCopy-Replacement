import SwiftUI
import VeriCopyCore

// The lines between cards and drives, drawn behind the nodes.
//
// How the pieces fit: every chip and tile publishes its bounds as an *anchor preference*
// keyed by its node id. A preference flows up the view tree, so the board collects all of
// them in one dictionary, converts each anchor into a rectangle in its own coordinate space
// with a GeometryReader, and hands those rectangles to a Canvas that draws the curves. The
// nodes never need to know where the others are.

enum BoardNode: Hashable {
    case slot(UUID)
    case drive(UUID)
}

struct BoardNodeKey: PreferenceKey {
    static var defaultValue: [BoardNode: Anchor<CGRect>] = [:]
    static func reduce(value: inout [BoardNode: Anchor<CGRect>], nextValue: () -> [BoardNode: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// One line on the board.
struct Connector: Identifiable {
    let id: String
    let from: BoardNode
    let to: BoardNode
    let visual: LegVisual
    /// The small pill on the active line ("A002 · 64%"), or a count ("2 queued").
    let label: String?
    /// Bytes per second of the running copy, which sets how fast the dots move.
    var speed: Double = 0
}

extension ProjectCoordinator {
    /// With backups reading the primary copy: each card to the primary, then the primary to
    /// each backup. With backups reading the card: each card to every drive.
    func connectors(for project: IngestProject, live: LiveLegs) -> [Connector] {
        guard let primary = project.primary else { return [] }
        let assigned = project.allSlots.filter { $0.card != nil }
        var lines: [Connector] = []

        func line(slot: CardSlot, to destination: IngestDestination) -> Connector? {
            guard let leg = slot.leg(for: destination.id) else { return nil }
            let visual = self.visual(of: leg, live: live)
            var label: String?
            if let f = visual.fraction { label = "\(slot.label) · \(Int((f * 100).rounded()))%" }
            return Connector(id: "\(slot.id)-\(destination.id)", from: .slot(slot.id), to: .drive(destination.id),
                             visual: visual, label: label,
                             speed: visual.isActive ? (live.leg(leg.id)?.job.speedBytesPerSecond ?? 0) : 0)
        }

        switch project.backupSource {
        case .card:
            for slot in assigned {
                for destination in project.destinations {
                    if let c = line(slot: slot, to: destination) { lines.append(c) }
                }
            }
        case .primaryCopy:
            for slot in assigned {
                if let c = line(slot: slot, to: primary) { lines.append(c) }
            }
            // One shared line per backup. It takes the state of whichever leg uses it now.
            for backup in project.backups {
                let legs = assigned.compactMap { slot in slot.leg(for: backup.id).map { (slot, $0) } }
                let visuals = legs.map { (slot, leg) in (slot, self.visual(of: leg, live: live)) }
                var visual = LegVisual.idle
                var label: String?
                var speed = 0.0
                let queued = visuals.filter { $0.1 == .queued }.count
                if let active = visuals.first(where: { $0.1.isActive }) {
                    visual = active.1
                    label = "\(active.0.label) · \(Int(((active.1.fraction ?? 0) * 100).rounded()))%"
                    speed = active.0.leg(for: backup.id).flatMap { live.leg($0.id) }?.job.speedBytesPerSecond ?? 0
                } else if queued > 0 {
                    visual = .queued
                    label = "\(queued) queued"
                } else if visuals.contains(where: { $0.1 == .failed }) {
                    visual = .failed
                } else if visuals.contains(where: { $0.1 == .held }) {
                    visual = .held
                } else if !visuals.isEmpty, visuals.allSatisfy({ $0.1 == .verified }) {
                    visual = .verified
                } else if visuals.contains(where: { $0.1 == .waiting }) {
                    visual = .waiting
                }
                lines.append(Connector(id: "primary-\(backup.id)", from: .drive(primary.id), to: .drive(backup.id),
                                       visual: visual, label: label, speed: speed))
            }
        }
        return lines
    }
}

/// Draws the connectors, and on the running one, dots that travel along it.
///
/// `TimelineView(.animation(paused:))` asks for a new frame on every display refresh, but only
/// while it is not paused. It is paused unless a leg of this project is running and motion is
/// allowed, so an idle board (or a long overnight run with the window hidden) draws nothing.
struct ConnectorLayer: View {
    let connectors: [Connector]
    let frames: [BoardNode: CGRect]
    let animate: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !animate)) { timeline in
            Canvas { context, _ in
                draw(in: &context, time: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Geometry

    /// Start and end points, with the lines into one node spread down its leading edge (and
    /// several lines out of one node spread down its trailing edge), so they don't overlap.
    private func endpoints() -> [String: (CGPoint, CGPoint)] {
        var result: [String: (CGPoint, CGPoint)] = [:]
        let incoming = Dictionary(grouping: connectors, by: \.to)
        let outgoing = Dictionary(grouping: connectors, by: \.from)

        func spread(_ index: Int, of count: Int, in rect: CGRect) -> CGFloat {
            let inset = min(18, rect.height / 4)
            let usable = rect.height - inset * 2
            return rect.minY + inset + usable * CGFloat(index + 1) / CGFloat(count + 1)
        }

        var entryY: [String: CGFloat] = [:]
        for (node, group) in incoming {
            guard let rect = frames[node] else { continue }
            let sorted = group.sorted { (frames[$0.from]?.midY ?? 0) < (frames[$1.from]?.midY ?? 0) }
            for (i, c) in sorted.enumerated() {
                entryY[c.id] = sorted.count == 1 ? rect.midY : spread(i, of: sorted.count, in: rect)
            }
        }
        var exitY: [String: CGFloat] = [:]
        for (node, group) in outgoing {
            guard let rect = frames[node] else { continue }
            let sorted = group.sorted { (frames[$0.to]?.midY ?? 0) < (frames[$1.to]?.midY ?? 0) }
            for (i, c) in sorted.enumerated() {
                exitY[c.id] = sorted.count == 1 ? rect.midY : spread(i, of: sorted.count, in: rect)
            }
        }
        for c in connectors {
            guard let from = frames[c.from], let to = frames[c.to] else { continue }
            result[c.id] = (CGPoint(x: from.maxX, y: exitY[c.id] ?? from.midY),
                            CGPoint(x: to.minX, y: entryY[c.id] ?? to.midY))
        }
        return result
    }

    /// A cubic Bézier that leaves the source horizontally and enters the target horizontally.
    private static func controls(_ a: CGPoint, _ b: CGPoint) -> (CGPoint, CGPoint) {
        let dx = max(40, (b.x - a.x) * 0.5)
        return (CGPoint(x: a.x + dx, y: a.y), CGPoint(x: b.x - dx, y: b.y))
    }

    private static func point(_ t: CGFloat, _ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint) -> CGPoint {
        let u = 1 - t
        let x = u * u * u * a.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * b.x
        let y = u * u * u * a.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * b.y
        return CGPoint(x: x, y: y)
    }

    // MARK: Drawing

    private func draw(in context: inout GraphicsContext, time: TimeInterval) {
        let ends = endpoints()
        // Quiet lines first, so the active one is drawn on top.
        let ordered = connectors.sorted { !$0.visual.isActive && $1.visual.isActive }
        for connector in ordered {
            guard let (a, b) = ends[connector.id] else { continue }
            let (c1, c2) = Self.controls(a, b)
            var path = Path()
            path.move(to: a)
            path.addCurve(to: b, control1: c1, control2: c2)
            stroke(path, connector: connector, in: &context, time: time)
            if connector.visual.isActive {
                if animate { drawParticles(connector, a, c1, c2, b, in: &context, time: time) }
            }
            if let label = connector.label {
                drawLabel(label, at: Self.point(0.5, a, c1, c2, b), visual: connector.visual, in: &context)
            }
        }
    }

    private func stroke(_ path: Path, connector: Connector, in context: inout GraphicsContext, time: TimeInterval) {
        let grey = Color.secondary
        switch connector.visual {
        case .verified:
            context.stroke(path, with: .color(StatusColor.verified.opacity(0.8)), lineWidth: 2)
        case .copying(let f), .verifying(let f):
            let color = connector.visual.color
            if animate {
                // Copying flows toward the drive; verifying reads the drive back, so it flows
                // the other way.
                let direction: Double = connector.visual == .verifying(f) ? 1 : -1
                let phase = CGFloat((time * 40).truncatingRemainder(dividingBy: 14) * direction)
                context.stroke(path, with: .color(color.opacity(0.35)), lineWidth: 2.5)
                context.stroke(path, with: .color(color),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [8, 6], dashPhase: phase))
            } else {
                // Without motion: the line fills up to the job's progress instead.
                context.stroke(path, with: .color(grey.opacity(0.4)),
                               style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                context.stroke(path.trimmedPath(from: 0, to: CGFloat(f)), with: .color(color), lineWidth: 2.5)
            }
        case .failed:
            context.stroke(path, with: .color(StatusColor.failed),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 4]))
        case .queued:
            context.stroke(path, with: .color(grey.opacity(0.7)), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
        case .held:
            context.stroke(path, with: .color(grey.opacity(0.7)),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 5]))
        case .waiting, .idle:
            context.stroke(path, with: .color(grey.opacity(0.35)), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
        }
    }

    /// Four glowing dots. Speed follows the log of the copy rate, so a fast copy looks fast
    /// without a slow one looking frozen.
    private func drawParticles(_ connector: Connector, _ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint,
                               in context: inout GraphicsContext, time: TimeInterval) {
        let megabytes = max(1, connector.speed / 1_000_000)
        let cyclesPerSecond = 0.22 * (1 + log10(megabytes) * 0.6)
        let reverse: Bool
        if case .verifying = connector.visual { reverse = true } else { reverse = false }
        let color = connector.visual.color
        let count = 4
        for i in 0..<count {
            var t = (time * cyclesPerSecond + Double(i) / Double(count)).truncatingRemainder(dividingBy: 1)
            if reverse { t = 1 - t }
            let p = Self.point(CGFloat(t), a, c1, c2, b)
            // Fade in and out at the ends so dots don't pop.
            let fade = min(1, min(t, 1 - t) * 6)
            let glow = Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12))
            context.fill(glow, with: .color(color.opacity(0.25 * fade)))
            let dot = Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5))
            context.fill(dot, with: .color(color.opacity(fade)))
        }
    }

    private func drawLabel(_ text: String, at point: CGPoint, visual: LegVisual, in context: inout GraphicsContext) {
        let resolved = context.resolve(Text(text).font(.caption2.weight(.semibold)).foregroundColor(.white))
        let size = resolved.measure(in: CGSize(width: 200, height: 40))
        let rect = CGRect(x: point.x - size.width / 2 - 6, y: point.y - size.height / 2 - 3,
                          width: size.width + 12, height: size.height + 6)
        let fill = visual.isActive ? visual.color : Color.gray
        context.fill(Path(roundedRect: rect, cornerRadius: rect.height / 2), with: .color(fill))
        context.draw(resolved, at: point, anchor: .center)
    }
}
