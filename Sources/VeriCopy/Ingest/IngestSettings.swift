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
