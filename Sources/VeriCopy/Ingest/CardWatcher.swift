import AppKit
import os
import Combine
import DiskArbitration
import Foundation

/// Notices camera cards as they are mounted and unmounted.
///
/// Looking at a card is limited to what the prompt allows before assignment: the volume's
/// metadata (name, UUID, capacity) and the names of its top-level folders. Nothing inside
/// those folders is read, and nothing is ever assigned here; ProjectCoordinator.assign is
/// only called from a button or a drop.
///
/// Every mount and unmount is also passed to ProjectCoordinator, whatever the settings, so a
/// copy waiting for a backup drive starts when the drive is plugged in.
@MainActor
final class CardWatcher: ObservableObject {
    static let shared = CardWatcher()

    /// Camera cards mounted right now. Empty unless Visual Ingest is showing and card
    /// detection is on.
    @Published private(set) var cards: [DetectedCard] = []
    /// Cards the user chose to ignore this launch, by card id.
    @Published private(set) var ignoredIDs: Set<String> = []

    private var observers: [NSObjectProtocol] = []
    private var lastActive: Bool?
    private var scanGeneration = 0

    /// Visual Ingest is the main window and "Notice camera cards" is on.
    var isActive: Bool {
        let defaults = UserDefaults.standard
        let visual = defaults.string(forKey: IngestSettingsKey.interfaceMode) == InterfaceMode.visual.rawValue
        let detection = defaults.object(forKey: IngestSettingsKey.cardDetectionEnabled) as? Bool ?? true
        return visual && detection
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.volumesChanged() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.volumesChanged() }
        })
        // Drop a card from the list as soon as it starts to go, not after.
        observers.append(center.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let path = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.standardizedFileURL.path
            MainActor.assumeIsolated {
                guard let self, let path else { return }
                self.cards.removeAll { $0.url.standardizedFileURL.path == path }
            }
        })
        // Settings changes arrive as a generic defaults notification. Rescan only when the
        // answer to "should cards be noticed?" actually flips.
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive != self.lastActive else { return }
                self.rescan()
            }
        })
        rescan()
    }

    private func volumesChanged() {
        ProjectCoordinator.shared.volumesChanged()
        rescan()
    }

    /// Lists mounted cards off the main thread: a slow reader must not stall the window.
    func rescan() {
        let active = isActive
        lastActive = active
        scanGeneration += 1
        let generation = scanGeneration
        guard active else {
            cards = []
            return
        }
        Task.detached(priority: .utility) {
            let found = Self.scanVolumes()
            await MainActor.run {
                guard generation == self.scanGeneration else { return }
                self.cards = found
            }
        }
    }

    func ignore(_ card: DetectedCard) {
        ignoredIDs.insert(card.id)
    }

    func stopIgnoring(_ card: DetectedCard) {
        ignoredIDs.remove(card.id)
    }

    func card(withID id: String) -> DetectedCard? {
        cards.first { $0.id == id }
    }

    /// Mounted cards not assigned to any slot and not ignored: what the banner offers.
    var unassignedCards: [DetectedCard] {
        cards.filter { !ignoredIDs.contains($0.id) && !ProjectCoordinator.shared.isDestination($0) && ProjectCoordinator.shared.assignedSlot(for: $0) == nil }
    }

    // MARK: - Finding cards

    nonisolated private static let volumeKeys: [URLResourceKey] = [
        .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey,
        .volumeNameKey, .volumeUUIDStringKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeLocalizedFormatDescriptionKey,
    ]

    /// A mounted .dmg, which macOS also reports as removable.
    nonisolated private static func isDiskImage(_ url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return description[kDADiskDescriptionDeviceProtocolKey as String] as? String == "Virtual Interface"
    }

    /// A card-like volume (see CardDetection.isCardVolume) that CardDetection.offersAsCard accepts.
    nonisolated static func scanVolumes() -> [DetectedCard] {
        let fm = FileManager.default
        let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: volumeKeys,
                                           options: [.skipHiddenVolumes]) ?? []
        return volumes.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(volumeKeys)) else { return nil }
            guard CardDetection.isCardVolume(removable: values.volumeIsRemovable,
                                             ejectable: values.volumeIsEjectable,
                                             isInternal: values.volumeIsInternal,
                                             local: values.volumeIsLocal) else { return nil }
            // Names only: this lists the root, it does not open anything inside it.
            let listing: [String]
            do {
                listing = try fm.contentsOfDirectory(atPath: url.path)
            } catch {
                // Usually macOS privacy: the app hasn't been allowed to see removable volumes.
                cardLog.error("Can't list \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
            let names = listing
                .filter(CardDetection.isCopyable)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let recognized = CardDetection.looksLikeCard(names)
            let removable = values.volumeIsRemovable == true
            let fixedDisk = CardDetection.isFixedDisk(removable: values.volumeIsRemovable,
                                                      ejectable: values.volumeIsEjectable)
            guard CardDetection.offersAsCard(names: names, removable: removable, fixedDisk: fixedDisk,
                                             diskImage: !recognized && removable && isDiskImage(url)) else {
                cardLog.debug("\(url.path, privacy: .public) doesn't look like a card")
                return nil
            }
            cardLog.info("Card found: \(url.path, privacy: .public)")
            return DetectedCard(url: url,
                                volumeUUID: values.volumeUUIDString,
                                name: values.volumeName ?? url.lastPathComponent,
                                totalBytes: values.volumeTotalCapacity.map(Int64.init),
                                availableBytes: values.volumeAvailableCapacity.map(Int64.init),
                                topLevelNames: names,
                                format: values.volumeLocalizedFormatDescription,
                                isRecognized: recognized)
        }
    }
}

/// Card detection messages, for Console or `log stream --predicate 'category == "cards"'`.
private let cardLog = Logger(subsystem: "com.spencerbrignac.vericopy", category: "cards")
