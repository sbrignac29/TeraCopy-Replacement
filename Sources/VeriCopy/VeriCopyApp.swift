import AppKit
import SwiftUI
import UserNotifications
import VeriCopyCore

@main
struct VeriCopyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var queue = QueueViewModel.shared

    var body: some Scene {
        WindowGroup("VeriCopy") {
            ContentView()
                .environmentObject(queue)
        }
        .defaultSize(width: 1100, height: 620)
        // Clamp the window's minimum size to the content's min frame so the fixed header and
        // footer (Copy button, etc.) can never be clipped by shrinking the window too far.
        .windowResizability(.contentMinSize)
        .commands {
            VeriCopyCommands(queue: queue)
        }

        // The FTP server's controls, from the toolbar's FTP Server button or Window ▸ FTP Server.
        // One window: opening it again brings it to the front. Opening it never starts the server.
        Window("FTP Server", id: FTPWindowView.windowID) {
            FTPWindowView()
        }
        .defaultSize(width: 520, height: 640)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            MenuBarPanel(queue: queue)
        } label: {
            MenuBarIcon(queue: queue)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set when macOS announces a restart, shutdown or logout. See `applicationShouldTerminate`.
    private var systemIsPoweringOff = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // Running jobs are saved as they go, and any job the last launch left unfinished comes
        // back marked interrupted. Before the API starts, so a dashboard asking after a job it
        // created before a restart finds it rather than an unknown id.
        QueueViewModel.shared.attachJobStore(JobStore(directory: JobStore.defaultDirectory))
        // Every job that ends gets a line here, kept after quitting and after Clear Finished,
        // for GET /api/history. Before the API starts, like the store.
        QueueViewModel.shared.attachHistoryLog(HistoryLog(directory: HistoryLog.defaultDirectory))
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemIsPoweringOff = true }
        }
        NotificationCoordinator.shared.start()
        PowerCoordinator.shared.start()
        // Loads settings only — the FTP server never auto-starts.
        FTPCoordinator.shared.start()
        // The local API does start here: it is loopback-only and allowlist-gated, and a
        // dashboard that needed a button press after every launch would not be usable.
        APICoordinator.shared.start()
        // Loads saved ingest projects. Never reads a card or starts a copy on its own: legs
        // that were mid-copy at the last quit come back as interrupted, with Re-queue.
        ProjectCoordinator.shared.start()
        // Follows mounts for the coordinator (a backup drive coming back) and, in Visual
        // Ingest with card detection on, lists camera cards. It never assigns or reads one.
        CardWatcher.shared.start()
        // Only with the -colorPreview YES launch flag: a panel for trying the mode switch's
        // colours without a rebuild.
        ColorPreview.openIfRequested()
    }

    /// Always drop the keep-awake assertion and close the listening socket on the way out.
    func applicationWillTerminate(_ notification: Notification) {
        QueueViewModel.shared.jobStore?.flush()
        QueueViewModel.shared.historyLog?.flush()
        FTPCoordinator.shared.shutdown()
        APICoordinator.shared.shutdown()
        PowerCoordinator.shared.shutdown()
    }

    /// Show completion banners even when VeriCopy is the frontmost app.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Normally quitting with the last window is right — but the countdown panel can be the
    /// only window on screen. Without this guard, cancelling the countdown would close that
    /// panel and immediately quit the app, which is exactly what the user just declined.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        QueueViewModel.shared.pendingCompletion == nil
    }

    /// Guard against accidentally quitting while the queue is running.
    ///
    /// Either way out keeps the running job resumable: its saved state is frozen before the job
    /// is stopped, so the next launch offers to resume it from where it got to.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = QueueViewModel.shared
        guard queue.queueActive else { return .terminateNow }

        // A restart or shutdown does not wait on a dialog, and holding it up with one would only
        // make macOS give up on the restart. The job is saved, so let it go.
        if systemIsPoweringOff {
            queue.suspendForTermination()
            queue.stopQueue()
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = "The queue is still running"
        alert.informativeText = "Quitting now stops the current job. VeriCopy keeps track of how far it got, "
            + "so you can resume it the next time you open the app: files it already verified are "
            + "checked again rather than copied again. Jobs still waiting in the queue are not started."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Continue Queue")
        alert.addButton(withTitle: "Quit Anyway")

        if alert.runModal() == .alertSecondButtonReturn {
            queue.suspendForTermination()
            queue.stopQueue()
            return .terminateNow
        }
        return .terminateCancel
    }
}
