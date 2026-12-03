import Foundation

/// Which main window VeriCopy shows. Both run the same queue; this only picks the view.
enum InterfaceMode: String, CaseIterable, Identifiable {
    case classic
    case visual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "Classic queue"
        case .visual: return "Visual ingest"
        }
    }

    var detail: String {
        switch self {
        case .classic: return "The job list with per-file results and statistics."
        case .visual: return "Projects, cameras and cards, drawn flowing to your primary drive and backups."
        }
    }

    /// Title case for the View menu.
    var menuTitle: String {
        switch self {
        case .classic: return "Classic Queue"
        case .visual: return "Visual Ingest"
        }
    }
}

/// What the Visual Ingest detail pane shows.
enum IngestDetailMode: String {
    case board
    case files
}

/// UserDefaults keys for Visual Ingest, shared by @AppStorage in Settings, the window and
/// the menus.
enum IngestSettingsKey {
    static let interfaceMode = "interfaceMode"
    static let cardDetectionEnabled = "cardDetectionEnabled"
    static let animation = "ingestAnimation"
    static let detailMode = "ingestDetailMode"
}

extension IngestSettingsKey {
    static let defaultCameras = "ingestDefaultCameras"
}

/// A camera New Project starts with, set up once in Settings ▸ Cameras so you don't retype
/// your usual cameras for every shoot.
struct DefaultCamera: Codable, Identifiable, Equatable {
    var id = UUID()
    var label: String
    var model = ""
    var prefix: String
    var cards = 2
    /// Added to every new project. Off ones are still offered first by "+ Add Camera".
    var isIncluded = false

    /// A, B, C and drone. Only the A camera is in a new project until you choose otherwise.
    static let starters: [DefaultCamera] = [
        DefaultCamera(label: "A-cam", prefix: "A", isIncluded: true),
        DefaultCamera(label: "B-cam", prefix: "B"),
        DefaultCamera(label: "C-cam", prefix: "C"),
        DefaultCamera(label: "Drone", prefix: "D"),
    ]

    static func load(from defaults: UserDefaults = .standard) -> [DefaultCamera] {
        guard let data = defaults.data(forKey: IngestSettingsKey.defaultCameras),
              let cameras = try? JSONDecoder().decode([DefaultCamera].self, from: data) else { return starters }
        return cameras
    }

    static func save(_ cameras: [DefaultCamera], to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(cameras) else { return }
        defaults.set(data, forKey: IngestSettingsKey.defaultCameras)
    }
}
