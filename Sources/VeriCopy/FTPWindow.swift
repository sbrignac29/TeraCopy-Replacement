import AppKit
import SwiftUI
import VeriCopyCore

/// The FTP server's own window, opened from the FTP Server button in the main window's toolbar
/// or from Window ▸ FTP Server. Everything camera upload needs is here: where photos go, the
/// login the camera uses, Start and Stop, what to type into the camera, and what has arrived.
///
/// Opening the window never starts the server, and closing it does not stop the server: the
/// toolbar button and the menu-bar icon show that it is still listening.
struct FTPWindowView: View {
    /// The scene's id, for `openWindow(id:)`.
    static let windowID = "ftp-server"

    /// How many received files the list shows, newest first.
    private static let receivedShown = 50

    @AppStorage(FTPCoordinator.Key.port) private var ftpPort = 21
    @AppStorage(FTPCoordinator.Key.username) private var ftpUsername = "camera"
    @AppStorage(FTPCoordinator.Key.rootPath) private var ftpRootPath = ""
    @AppStorage(FTPCoordinator.Key.lanOnly) private var ftpLanOnly = true
    @AppStorage(FTPCoordinator.Key.overwrite) private var ftpOverwrite = false

    @ObservedObject private var ftp = FTPCoordinator.shared

    /// Mirrors the Keychain-backed password; filled in `.task`, never persisted to defaults.
    @State private var ftpPassword = ""
    @State private var showsActivity = false

    var body: some View {
        Form {
            setupSection
            sessionSection
            receivedSection
            activitySection
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 440)
        .task {
            // Only shown if this launch already read it; never reads the Keychain itself, so
            // opening the window does not prompt. A saved but unread password shows as a
            // placeholder instead.
            ftpPassword = ftp.password
        }
    }

    // MARK: Setup

    private var setupSection: some View {
        Section {
            HStack {
                Text("Save photos to:")
                Spacer()
                Text(ftpRootPath.isEmpty ? "No folder chosen"
                                         : URL(fileURLWithPath: ftpRootPath).lastPathComponent)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Button("Choose…") { chooseReceiveFolder() }
                    .disabled(ftp.isRunning)
            }

            TextField("Username", text: $ftpUsername)
                .disabled(ftp.isRunning)
            SecureField("Password", text: $ftpPassword,
                        prompt: Text(ftp.hasPassword && ftpPassword.isEmpty ? "Saved in Keychain" : ""))
                .disabled(ftp.isRunning)
                .onChange(of: ftpPassword) { _, new in
                    // Writes the Keychain only when the password actually changes: not on a
                    // plain re-render, and not when `.task` fills the field in.
                    guard new != ftp.password else { return }
                    ftp.setPassword(new)
                }

            Picker("Port:", selection: $ftpPort) {
                Text("21 (standard)").tag(21)
                Text("2121").tag(2121)
                Text("8021").tag(8021)
            }
            .disabled(ftp.isRunning)

            Toggle("Only accept connections from my local network", isOn: $ftpLanOnly)
                .disabled(ftp.isRunning)
            Toggle("Overwrite files with the same name", isOn: $ftpOverwrite)
                .disabled(ftp.isRunning)
            Text(ftpOverwrite
                 ? "⚠️ An incoming photo will replace an existing file with the same name."
                 : "An incoming photo that matches an existing name is saved alongside it "
                   + "(“DSC_0001 2.CR3”) — nothing already on disk is replaced.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Camera upload (FTP)")
        } footer: {
            Text("Photos are checksum-verified as they arrive: VeriCopy hashes the incoming "
                 + "data, then re-reads the saved file from disk to confirm it matches.")
        }
    }

    // MARK: Session

    private var sessionSection: some View {
        Section {
            HStack(spacing: 8) {
                Circle()
                    .fill(ftp.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                Text(ftp.isRunning
                     ? (ftp.connectedClient.map { "Camera connected (\($0))" } ?? "Waiting for camera…")
                     : "Not receiving")
                    .foregroundStyle(.secondary)
                Spacer()
                if ftp.isRunning {
                    Button("Stop Receiving") { ftp.stopReceiving() }
                } else {
                    Button("Start Receiving") { ftp.startReceiving() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!ftp.canStart)
                        .help(ftp.startBlockedReason ?? "")
                }
            }

            if let reason = ftp.startBlockedReason, !ftp.isRunning {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }

            if ftp.isRunning {
                // Exactly what to type into the camera.
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                    GridRow {
                        Text("Address").foregroundStyle(.secondary)
                        Text(ftp.advertisedAddress ?? "—").textSelection(.enabled).bold()
                    }
                    GridRow {
                        Text("Port").foregroundStyle(.secondary)
                        Text("\(ftp.listeningPort)").textSelection(.enabled).bold()
                    }
                    GridRow {
                        Text("Username").foregroundStyle(.secondary)
                        Text(ftpUsername).textSelection(.enabled).bold()
                    }
                    GridRow {
                        Text("Mode").foregroundStyle(.secondary)
                        Text("Passive or Active — both work").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }

            if let status = ftp.statusMessage {
                Label(status, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Session")
        } footer: {
            Text("Closing this window leaves the server running. Stop it here or from the menu-bar icon.")
        }
    }

    // MARK: Received

    @ViewBuilder
    private var receivedSection: some View {
        if !ftp.receivedFiles.isEmpty {
            Section {
                ForEach(ftp.receivedFiles.prefix(Self.receivedShown)) { file in
                    HStack(spacing: 6) {
                        // Not verified means the saved file did not match: a failure.
                        Image(systemName: file.verified ? "checkmark.seal.fill" : failureSymbolName)
                            .foregroundStyle(file.verified ? StatusColor.verified : StatusColor.failed)
                            .accessibilityLabel(file.verified ? "Verified" : "Did not verify")
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(byteText(file.size))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                HStack {
                    Button("Create job from received files") {
                        ftp.createJobFromReceivedFiles()
                    }
                    Spacer()
                    Button("Clear") { ftp.clearReceivedList() }
                }
            } header: {
                Text("Received (\(ftp.receivedFiles.count))")
            } footer: {
                Text(receivedFooter)
            }
        }
    }

    private var receivedFooter: String {
        let createJob = "“Create job” queues every received file for a verified copy to another "
            + "drive — an ingest-then-backup in one pass."
        guard ftp.receivedFiles.count > Self.receivedShown else { return createJob }
        return "Showing the latest \(Self.receivedShown). " + createJob
    }

    // MARK: Activity

    /// The server's own log: connections, logins and each transfer, newest first. The
    /// password a camera sends is never written to it.
    private var activitySection: some View {
        Section {
            DisclosureGroup("Activity", isExpanded: $showsActivity) {
                if ftp.log.isEmpty {
                    Text("Connections, logins and transfers appear here while the server runs.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        Text(ftp.log.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                }
            }
        }
    }

    private func chooseReceiveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder your camera should upload into"
        if panel.runModal() == .OK, let url = panel.url {
            ftpRootPath = url.standardizedFileURL.path
        }
    }
}
