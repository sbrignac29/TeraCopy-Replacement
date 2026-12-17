import AppKit
import Foundation
import VeriCopyCore

// A report for a classic job, like the offload reports Visual Ingest writes per card: what was
// copied from where to where, when, how fast, whether it verified, which files need attention
// and what the clips are. Written as JSON, HTML and a PDF made from that HTML into a `_Reports`
// folder at the top of the destination, beside the folders the job copied, never inside one.
// Reuses the offload report's clip reading, page style and PDF maker (OffloadReport.swift).

// MARK: - Model

struct JobReport: Codable {
    struct Problem: Codable {
        var path: String
        var message: String
    }

    /// Every file of the job, with its checksum, for scripts and asset managers. JSON only.
    struct File: Codable {
        var path: String
        var sizeBytes: Int64
        var status: String
        var checksum: String?
        var message: String?
    }

    var generator: String
    var createdAt: Date
    var title: String
    var mode: String
    var checksum: String
    var verification: String
    var sources: [String]
    var destination: String
    var startedAt: Date?
    var finishedAt: Date?
    var durationSeconds: Double?
    var averageBytesPerSecond: Double?
    /// "All 412 files verified", "3 files failed", in the app's words.
    var status: String
    var allGood: Bool
    var fileCount: Int
    var totalBytes: Int64
    var copiedCount: Int
    var verifiedCount: Int
    var skippedCount: Int
    var failedCount: Int
    var ascMHLPaths: [String]
    var failures: [Problem]
    var skipped: [Problem]
    var clips: [OffloadReport.Clip]
    var files: [File]
    var notes: [String]
}

// MARK: - Building and writing

extension TransferJob {
    /// A finished job can have its report written (again) from the menu or the footer.
    var canWriteReport: Bool {
        state == .finished && !reportStatus.isWriting && destination != nil && !items.isEmpty && !replacesExisting
            && summary?.fatalError == nil
    }

    /// The job's report as things stand now. Clips are listed by name; `writeReport` reads them.
    func makeReport() -> JobReport? {
        guard let destination else { return nil }
        let summary = self.summary ?? TransferSummary()
        let counts = statusCounts
        let unverified = apiTally.unverified
        let failures = items.filter { $0.status == .failed }
            .map { JobReport.Problem(path: $0.relativePath, message: $0.message ?? "Failed") }
        let skipped = items.filter { $0.status == .skipped }
            .map { JobReport.Problem(path: $0.relativePath, message: $0.message ?? "Skipped") }
        let landed: [ItemStatus] = [.done, .doneNoVerify, .copied]
        let clips = items.filter { landed.contains($0.status) && ReportWriter.isClip($0.relativePath) }
            .map { OffloadReport.Clip(name: $0.fileName, path: ChecksumManifest.manifestPath(for: $0), sizeBytes: $0.size) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let files = items.map { item in
            JobReport.File(path: ChecksumManifest.manifestPath(for: item), sizeBytes: item.size,
                           status: Self.words(for: item.status), checksum: item.checksum, message: item.message)
        }

        let verb = mode == .verify ? "checked" : (mode == .move ? "moved" : "copied")
        var status: String
        let allGood = !summary.cancelled && summary.driveLost == nil && summary.fatalError == nil && counts.failed == 0
        if let lost = summary.driveLost {
            status = "Stopped: \(lost)"
        } else if summary.cancelled {
            status = "Cancelled after \(counts.copied) of \(counts.total) files"
        } else if counts.failed > 0 {
            status = "\(counts.failed) file\(counts.failed == 1 ? "" : "s") failed"
        } else if unverified > 0 {
            status = "\(counts.copied) file\(counts.copied == 1 ? "" : "s") \(verb), \(unverified) not verified"
        } else {
            status = counts.copied == 1 ? "1 file \(verb) and verified" : "All \(counts.copied) files \(verb) and verified"
        }
        if counts.skipped > 0 { status += "; \(counts.skipped) skipped" }

        let seconds = summary.elapsed > 0 ? summary.elapsed : nil
        let mhl = (mhlReport?.histories ?? []).filter { $0.manifestName != nil }.map {
            destination.appendingPathComponent($0.path).appendingPathComponent(ASCMHL.folderName).path
        }
        return JobReport(
            generator: "VeriCopy " + AppVersion.mhlToolVersion, createdAt: Date(), title: name,
            mode: mode.rawValue, checksum: algorithm.rawValue, verification: verification.phrase,
            sources: sourceRoots.map(\.path).sorted(), destination: destination.path,
            startedAt: startedAt, finishedAt: finishedAt, durationSeconds: seconds,
            averageBytesPerSecond: seconds.flatMap { summary.bytesCopied > 0 ? Double(summary.bytesCopied) / $0 : nil },
            status: status, allGood: allGood, fileCount: counts.total, totalBytes: totalBytes,
            copiedCount: counts.copied, verifiedCount: counts.verified, skippedCount: counts.skipped,
            failedCount: counts.failed, ascMHLPaths: mhl, failures: failures, skipped: skipped,
            clips: clips, files: files, notes: [])
    }

    static func words(for status: ItemStatus) -> String {
        switch status {
        case .pending: return "Not copied"
        case .copying: return "Copying"
        case .verifying: return "Verifying"
        case .copied: return "Copied, not yet verified"
        case .done: return "Verified"
        case .doneNoVerify: return "Copied, not verified"
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        }
    }

    /// Where this job's reports go: `_Reports` at the top of the destination.
    var reportsFolder: URL? {
        destination?.appendingPathComponent(ReportWriter.folderName, isDirectory: true)
    }

    /// Reads the clips from the destination, renders the page and its PDF, and writes all three.
    /// `automatic` is the end-of-job write: it speaks up only when it fails.
    func writeReport(automatic: Bool) async {
        guard !reportStatus.isWriting, var report = makeReport(), let destination,
              let folder = reportsFolder else { return }
        reportStatus.isWriting = true
        defer { reportStatus.isWriting = false }

        var thumbnails: [String: String] = [:]
        let makesThumbnails = report.clips.count <= ReportWriter.thumbnailLimit
        if !makesThumbnails {
            report.notes.append("No thumbnails: this report lists \(report.clips.count) clips, more than the "
                + "\(ReportWriter.thumbnailLimit) a report shows thumbnails for.")
        }
        for k in report.clips.indices {
            let clip = report.clips[k]
            let url = destination.appendingPathComponent(clip.path)
            report.clips[k] = await ClipReader.read(clip, at: url)
            if makesThumbnails, let thumb = await ClipReader.thumbnail(url) { thumbnails[clip.path] = thumb }
        }

        let html = JobReportHTML.render(report, thumbnails: thumbnails)
        let pdf = await ReportPDF.make(html: html)
        let stamp = Self.reportStamp.string(from: report.finishedAt ?? report.createdAt)
        do {
            let url = try ReportWriter.write(report, html: html, pdf: pdf, to: folder, base: "\(name) \(stamp)")
            reportStatus.url = url
            if !automatic { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch {
            QueueViewModel.shared.alertMessage = "\(name): no report written — \(error.localizedDescription)"
        }
    }

    /// "2026-12-16 1432", so a job run again doesn't replace its earlier report.
    private static let reportStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter
    }()
}

// MARK: - HTML

enum JobReportHTML {
    /// More rows than this in the skipped table and the page lists only the first ones; the
    /// JSON always has them all.
    static let skippedLimit = 200

    static func render(_ report: JobReport, thumbnails: [String: String]) -> String {
        let e = ReportHTML.escape
        var html = """
            <!DOCTYPE html>
            <html lang="en"><head><meta charset="utf-8"><meta name="color-scheme" content="light">
            <title>\(e(report.title))</title><style>\(ReportHTML.css)</style></head><body>
            <header class="row"><div><h1>\(e(report.title))</h1>
            <p class="sub">\(e(report.mode)) · \(e(report.checksum)), \(e(report.verification))</p></div></header>

            """

        html += "<p class=\"row \(report.allGood ? "ok" : "bad")\">\(report.allGood ? "✓ " : "✕ ")\(e(report.status))</p>\n"
        html += "<table>"
        func fact(_ label: String, _ value: String, mono: Bool = false) {
            guard !value.isEmpty else { return }
            html += "<tr class=\"row\"><th>\(e(label))</th><td\(mono ? " class=\"mono\"" : "")>\(value)</td></tr>\n"
        }
        // Files added one by one are each a source: list the first few, the JSON has them all.
        var sourceLines = report.sources.prefix(10).map(e)
        if report.sources.count > 10 { sourceLines.append("<span class=\"note\">and \(report.sources.count - 10) more</span>") }
        fact(report.sources.count == 1 ? "Source" : "Sources", sourceLines.joined(separator: "<br>"), mono: true)
        fact(report.mode == "Verify" ? "Checked against" : "Destination", e(report.destination), mono: true)
        fact("Started", e(ReportHTML.date(report.startedAt)))
        fact("Finished", e(ReportHTML.date(report.finishedAt)))
        fact("Time", ReportHTML.duration(report.durationSeconds))
        fact("Average speed", report.averageBytesPerSecond.map { e(ReportHTML.bytes(Int64($0)) + "/s") } ?? "")
        fact("Files", "\(report.fileCount) · \(e(ReportHTML.bytes(report.totalBytes)))")
        var counts = ["\(report.copiedCount) \(report.mode == "Verify" ? "checked" : "copied")",
                      "\(report.verifiedCount) verified"]
        if report.skippedCount > 0 { counts.append("\(report.skippedCount) skipped") }
        if report.failedCount > 0 { counts.append("<span class=\"bad\">\(report.failedCount) failed</span>") }
        fact("Results", counts.joined(separator: " · "))
        fact("ASC MHL", report.ascMHLPaths.map(e).joined(separator: "<br>"), mono: true)
        html += "</table>\n"

        if !report.failures.isEmpty {
            html += "<h2 class=\"bad\">Files that need attention</h2><table><tr><th>File</th><th>Problem</th></tr>\n"
            for failure in report.failures {
                html += "<tr class=\"row\"><td class=\"mono\">\(e(failure.path))</td><td>\(e(failure.message))</td></tr>\n"
            }
            html += "</table>\n"
        }
        if !report.skipped.isEmpty {
            html += "<h2>Skipped</h2><table><tr><th>File</th><th>Why</th></tr>\n"
            for skip in report.skipped.prefix(skippedLimit) {
                html += "<tr class=\"row\"><td class=\"mono\">\(e(skip.path))</td><td>\(e(skip.message))</td></tr>\n"
            }
            html += "</table>\n"
            if report.skipped.count > skippedLimit {
                html += "<p class=\"note row\">And \(report.skipped.count - skippedLimit) more, listed in the JSON report.</p>\n"
            }
        }

        if !report.clips.isEmpty {
            let showsThumbs = !thumbnails.isEmpty
            html += "<h2>Clips</h2><table><tr>" + (showsThumbs ? "<th></th>" : "")
                + "<th>Clip</th><th class=\"num\">Size</th><th class=\"num\">Duration</th><th>Codec</th>"
                + "<th>Resolution</th><th class=\"num\">fps</th><th>Start TC</th></tr>\n"
            for clip in report.clips {
                let resolution = clip.width.flatMap { w in clip.height.map { "\(w) × \($0)" } } ?? ""
                let fps = clip.frameRate.map { String(format: $0.rounded() == $0 ? "%.0f" : "%.3f", $0) } ?? ""
                html += "<tr class=\"row\">"
                if showsThumbs {
                    html += "<td>" + (thumbnails[clip.path].map { "<img class=\"thumb\" src=\"\($0)\" alt=\"\">" } ?? "") + "</td>"
                }
                html += "<td class=\"mono\">\(e(clip.path))</td>"
                    + "<td class=\"num\">\(ReportHTML.bytes(clip.sizeBytes))</td><td class=\"num\">\(ReportHTML.duration(clip.durationSeconds))</td>"
                    + "<td>\(e(clip.codec ?? ""))</td><td>\(resolution)</td><td class=\"num\">\(fps)</td>"
                    + "<td class=\"mono\">\(e(clip.startTimecode ?? ""))</td></tr>\n"
            }
            html += "</table>\n"
        }
        for note in report.notes { html += "<p class=\"note row\">\(e(note))</p>\n" }
        html += "<footer class=\"row\">\(e(report.generator)) · \(e(ReportHTML.date(report.createdAt)))</footer>\n</body></html>\n"
        return html
    }
}
