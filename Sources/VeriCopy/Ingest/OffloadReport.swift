import AppKit
import AVFoundation
import Foundation
import QuickLookThumbnailing
import VeriCopyCore
import WebKit

// Offload reports: what was copied, where, when, how much, whether it verified, and what the
// clips are. One per card when it settles, and one per shooting day on request. Each is
// written as JSON (for scripts and asset managers), a self-contained HTML page and a PDF made
// from that page, into a `_Reports` folder at the project level on every drive. Never inside a
// card folder: backups copy card folders, and a report there would be copied as footage.

// MARK: - Model

/// Built only from what VeriCopy already records, plus what can be read from the primary copy
/// of each clip. Codable, so it is written as JSON beside the HTML.
struct OffloadReport: Codable {
    struct Day: Codable {
        var label: String
        var date: Date
    }

    struct Card: Codable {
        var slot: String
        var camera: String
        var cameraModel: String?
        var reelName: String?
        var volumeName: String
        var capacityBytes: Int64?
        var usedBytes: Int64
        var assignedAt: Date?
        var day: Day
        /// "Safe to format", "1 file failed on Working SSD", in the app's words.
        var status: String
        var safeToFormat: Bool
        var fileCount: Int
        var totalBytes: Int64
        var copies: [Copy]
        var cardReread: Reread?
        var clips: [Clip]
    }

    struct Copy: Codable {
        var role: String
        var drive: String
        var folder: String
        var state: String
        var startedAt: Date?
        var finishedAt: Date?
        var durationSeconds: Double?
        var averageBytesPerSecond: Double?
        var fileCount: Int
        var verifiedCount: Int
        var totalBytes: Int64
        var hashCheck: HashCheck?
        var manifestPath: String?
        var ascMHLPath: String?
        var failures: [LegFailure]
        var note: String?
    }

    struct Reread: Codable {
        var state: String
        var matched: Int
        var total: Int
        var failures: [LegFailure]
        var finishedAt: Date?
    }

    /// One media file. Blank where AVFoundation can't read the format (R3D, ARRIRAW, BRAW).
    struct Clip: Codable {
        var name: String
        /// Relative to the card folder.
        var path: String
        var sizeBytes: Int64
        var durationSeconds: Double?
        var codec: String?
        var width: Int?
        var height: Int?
        var frameRate: Double?
        var startTimecode: String?
    }

    var generator: String
    var createdAt: Date
    var project: String
    var title: String
    var days: [Day]
    var checksum: String
    var verification: String
    var cards: [Card]
    /// Things the reader should know about the report itself, such as thumbnails left out.
    var notes: [String]
}

// MARK: - Building

extension ProjectCoordinator {
    /// The report for some of a project's cards, as things stand now. Clips are listed with
    /// their names and sizes only; `ReportWriter` fills in what AVFoundation can read.
    func makeReport(projectID: UUID, slotIDs: [UUID], title: String) -> OffloadReport? {
        guard let project = project(projectID) else { return nil }
        var cards: [OffloadReport.Card] = []
        for camera in project.cameras {
            for slot in camera.slots where slotIDs.contains(slot.id) {
                guard let card = slot.card else { continue }
                cards.append(cardReport(project: project, camera: camera, slot: slot, card: card))
            }
        }
        let days = project.days.filter { day in cards.contains { $0.day.label == day.label } }
            .map { OffloadReport.Day(label: $0.label, date: $0.date) }
        return OffloadReport(generator: "VeriCopy " + Self.versionText, createdAt: Date(), project: project.name,
                             title: title, days: days, checksum: project.algorithm.rawValue,
                             verification: project.verification.phrase, cards: cards, notes: [])
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    private func cardReport(project: IngestProject, camera: Camera, slot: CardSlot,
                            card: CardIdentity) -> OffloadReport.Card {
        let day = project.day(of: slot)
        let primaryLeg = slot.legs.first { $0.destinationID == project.primary?.id }
        let copies = slot.legs.compactMap { leg -> OffloadReport.Copy? in
            guard let destination = project.destination(leg.destinationID) else { return nil }
            let folder = project.cardFolder(on: destination, camera: camera, slot: slot)
            let seconds = leg.elapsed ?? leg.finishedAt.flatMap { end in leg.startedAt.map { end.timeIntervalSince($0) } }
            return OffloadReport.Copy(
                role: destination.role.title, drive: destination.name, folder: folder.path,
                state: Self.words(for: leg.state), startedAt: leg.startedAt, finishedAt: leg.finishedAt,
                durationSeconds: seconds,
                averageBytesPerSecond: seconds.flatMap { $0 > 0 && leg.totalBytes > 0 ? Double(leg.totalBytes) / $0 : nil },
                fileCount: leg.fileCount, verifiedCount: leg.verifiedCount, totalBytes: leg.totalBytes,
                hashCheck: leg.hashCheck, manifestPath: leg.manifestPath,
                ascMHLPath: leg.mhlFileCount != nil ? folder.appendingPathComponent(ASCMHL.folderName).path : nil,
                failures: leg.failures, note: leg.note)
        }
        var reread: OffloadReport.Reread?
        if let check = slot.cardCheck {
            reread = OffloadReport.Reread(state: Self.words(for: check.state), matched: check.matched,
                                          total: check.total, failures: check.failures, finishedAt: check.finishedAt)
        }
        // The files the primary copy verified, so the clip table describes what is on the drive.
        let map = primaryLeg.flatMap { checksums(forLeg: $0.id) } ?? [:]
        let clips = map.keys.filter(ReportWriter.isClip).sorted().map { path in
            OffloadReport.Clip(name: (path as NSString).lastPathComponent, path: path, sizeBytes: 0)
        }
        return OffloadReport.Card(
            slot: slot.label, camera: camera.label, cameraModel: camera.model.isEmpty ? nil : camera.model,
            reelName: card.reelName, volumeName: card.volumeName, capacityBytes: card.totalBytes,
            usedBytes: card.usedBytes, assignedAt: slot.assignedAt,
            day: OffloadReport.Day(label: day.label, date: day.date),
            status: reportStatus(project: project, slot: slot), safeToFormat: isSafeToFormat(slotID: slot.id),
            fileCount: primaryLeg?.fileCount ?? 0, totalBytes: primaryLeg?.totalBytes ?? 0,
            copies: copies, cardReread: reread, clips: clips)
    }

    /// The card's status in the app's words, naming the drive where something failed.
    func reportStatus(project: IngestProject, slot: CardSlot) -> String {
        if isSafeToFormat(slotID: slot.id) { return "Safe to format" }
        var parts: [String] = []
        for leg in slot.legs where leg.state.isFailed {
            let drive = project.destination(leg.destinationID)?.name ?? "a drive"
            let n = leg.failures.count
            parts.append(n > 0 ? "\(n) file\(n == 1 ? "" : "s") failed on \(drive)" : "The copy to \(drive) failed")
        }
        if project.rereadsCard, let check = slot.cardCheck, !check.failures.isEmpty {
            let n = check.failures.count
            parts.append("\(n) file\(n == 1 ? "" : "s") read differently the second time")
        }
        if parts.isEmpty { return chipStatus(project: project, slot: slot, live: LiveLegs()).text }
        return parts.joined(separator: "; ")
    }

    static func words(for state: LegState) -> String {
        switch state {
        case .notStarted: return "Not started"
        case .waitingForDrive: return "Waiting for the drive"
        case .waitingForCard: return "Waiting for the card"
        case .queued: return "Queued"
        case .running: return "Copying"
        case .verified: return "Verified"
        case .failed(let n): return n > 0 ? "Failed (\(n) file\(n == 1 ? "" : "s"))" : "Failed"
        case .held: return "Held"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted"
        }
    }
}

// MARK: - Clips

enum ClipReader {
    /// What AVFoundation can tell about one clip, read from the primary copy. Anything it
    /// can't read is left blank; this never throws.
    static func read(_ clip: OffloadReport.Clip, at url: URL) async -> OffloadReport.Clip {
        var clip = clip
        clip.sizeBytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard ReportWriter.avFoundationReads(url.pathExtension) else { return clip }
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 {
            clip.durationSeconds = duration.seconds
        }
        if let video = try? await asset.loadTracks(withMediaType: .video).first {
            if let size = try? await video.load(.naturalSize) {
                clip.width = Int(abs(size.width).rounded())
                clip.height = Int(abs(size.height).rounded())
            }
            if let rate = try? await video.load(.nominalFrameRate), rate > 0 {
                clip.frameRate = Double(rate)
            }
            if let format = try? await video.load(.formatDescriptions).first {
                clip.codec = codecName(CMFormatDescriptionGetMediaSubType(format))
            }
        }
        clip.startTimecode = await startTimecode(asset)
        return clip
    }

    static func codecName(_ code: FourCharCode) -> String {
        let known: [FourCharCode: String] = [
            kCMVideoCodecType_H264: "H.264", kCMVideoCodecType_HEVC: "HEVC",
            kCMVideoCodecType_AppleProRes422: "ProRes 422", kCMVideoCodecType_AppleProRes422HQ: "ProRes 422 HQ",
            kCMVideoCodecType_AppleProRes422LT: "ProRes 422 LT", kCMVideoCodecType_AppleProRes422Proxy: "ProRes 422 Proxy",
            kCMVideoCodecType_AppleProRes4444: "ProRes 4444", kCMVideoCodecType_AppleProRes4444XQ: "ProRes 4444 XQ",
            kCMVideoCodecType_AppleProResRAW: "ProRes RAW", kCMVideoCodecType_AppleProResRAWHQ: "ProRes RAW HQ",
        ]
        if let name = known[code] { return name }
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        let text = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
        return text.isEmpty ? String(code) : text
    }

    /// The first frame's timecode from a QuickTime or MP4 timecode track, as HH:MM:SS:FF
    /// (with ; before the frames for drop-frame).
    static func startTimecode(_ asset: AVURLAsset) async -> String? {
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first,
              let format = try? await track.load(.formatDescriptions).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        // The first buffers can be empty markers: the frame number is in the first with data.
        var block: CMBlockBuffer?
        for _ in 0..<8 {
            guard let sample = output.copyNextSampleBuffer() else { break }
            if let data = CMSampleBufferGetDataBuffer(sample) {
                block = data
                break
            }
        }
        guard let block else { return nil }
        var value: UInt32 = 0
        guard CMBlockBufferGetDataLength(block) >= 4,
              CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &value) == noErr else { return nil }
        let frameNumber = Int(UInt32(bigEndian: value))
        let quanta = Int(CMTimeCodeFormatDescriptionGetFrameQuanta(format))
        guard quanta > 0 else { return nil }
        let dropFrame = CMTimeCodeFormatDescriptionGetTimeCodeFlags(format) & kCMTimeCodeFlag_DropFrame != 0
        var frames = frameNumber
        if dropFrame, quanta == 30 || quanta == 60 {
            // SMPTE drop-frame: 2 (or 4) frame numbers skipped each minute except every tenth.
            let drop = quanta / 15
            let perTenMinutes = quanta * 600 - drop * 9
            let perMinute = quanta * 60 - drop
            let tens = frames / perTenMinutes
            let rest = frames % perTenMinutes
            frames += drop * 9 * tens + (rest > drop ? drop * ((rest - drop) / perMinute) : 0)
        }
        let ff = frames % quanta
        let seconds = frames / quanta
        return String(format: "%02d:%02d:%02d%@%02d", (seconds / 3600) % 24, (seconds / 60) % 60, seconds % 60,
                      dropFrame ? ";" : ":", ff)
    }

    /// A small JPEG of the clip as a data URI, made by Quick Look from the primary copy. Nil
    /// when Quick Look can't, or takes longer than a few seconds.
    static func thumbnail(_ url: URL) async -> String? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 160, height: 90),
                                                   scale: 2, representationTypes: .thumbnail)
        let image: CGImage? = await withTaskGroup(of: CGImage?.self) { group in
            group.addTask { try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage }
            group.addTask {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            QLThumbnailGenerator.shared.cancel(request)
            return first
        }
        guard let image,
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
        else { return nil }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }
}

// MARK: - HTML

enum ReportHTML {
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(character)
            }
        }
        return out
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private static func date(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static let css = """
        :root { color-scheme: light; }
        * { box-sizing: border-box; }
        body { font: 10pt -apple-system, "Helvetica Neue", Helvetica, Arial, sans-serif; color: #1d1d1f;
               background: #fff; margin: 0; padding: 24px; }
        header { display: flex; align-items: center; gap: 16px; border-bottom: 2px solid #1d1d1f;
                 padding-bottom: 12px; margin-bottom: 16px; }
        header img { max-height: 56px; max-width: 200px; }
        h1 { font-size: 18pt; margin: 0; }
        h2 { font-size: 13pt; margin: 22px 0 6px; }
        h3 { font-size: 11pt; margin: 14px 0 4px; }
        .sub { color: #555; margin: 2px 0 0; }
        table { width: 100%; border-collapse: collapse; margin: 4px 0 10px; }
        th, td { text-align: left; padding: 4px 6px; border-bottom: 1px solid #ddd; vertical-align: top; }
        th { background: #f2f2f2; font-weight: 600; }
        td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }
        tr.main td { border-bottom: none; }
        tr.paths td { padding-top: 0; }
        .mono { font-family: Menlo, monospace; font-size: 8.5pt; word-break: break-all; }
        .ok { color: #1a7f37; font-weight: 600; }
        .bad { color: #c62828; font-weight: 600; }
        .note { color: #555; }
        img.thumb { width: 96px; height: 54px; object-fit: cover; background: #eee; display: block; }
        footer { margin-top: 24px; color: #777; font-size: 8pt; }
        """

    /// One self-contained page: inline CSS, images as data URIs, light colours whatever the
    /// viewer's appearance. Data rows carry class "row": the PDF breaks pages only after one,
    /// so a heading always stays with what follows it.
    static func render(_ report: OffloadReport, thumbnails: [String: String], logo: String?) -> String {
        var html = """
            <!DOCTYPE html>
            <html lang="en"><head><meta charset="utf-8"><meta name="color-scheme" content="light">
            <title>\(escape(report.title))</title><style>\(css)</style></head><body>
            <header class="row">
            """
        if let logo { html += "<img src=\"\(logo)\" alt=\"\">" }
        let dayText = report.days.map { "\($0.label) · \($0.date.formatted(date: .long, time: .omitted))" }
            .joined(separator: ", ")
        html += "<div><h1>\(escape(report.title))</h1><p class=\"sub\">\(escape(report.project))"
            + (dayText.isEmpty ? "" : " · \(escape(dayText))")
            + " · \(escape(report.checksum)), \(escape(report.verification))</p></div></header>\n"

        // One status line per card.
        html += "<h2>Summary</h2><table><tr><th>Card</th><th>Camera</th><th>Reel</th>"
            + "<th class=\"num\">Files</th><th class=\"num\">Size</th><th>Status</th></tr>\n"
        for card in report.cards {
            html += "<tr class=\"row\"><td>\(escape(card.slot))</td><td>\(escape(card.camera))</td>"
                + "<td>\(escape(card.reelName ?? ""))</td><td class=\"num\">\(card.fileCount)</td>"
                + "<td class=\"num\">\(bytes(card.totalBytes))</td>"
                + "<td class=\"\(card.safeToFormat ? "ok" : "bad")\">\(card.safeToFormat ? "✓ " : "✕ ")\(escape(card.status))</td></tr>\n"
        }
        html += "</table>\n"

        for card in report.cards {
            html += "<h2>\(escape(card.slot)) · \(escape(card.camera))"
                + (card.cameraModel.map { ", \(escape($0))" } ?? "") + "</h2>\n"
            var facts = ["Card \(escape(card.volumeName))", "\(bytes(card.usedBytes)) used"]
            if let capacity = card.capacityBytes { facts.append("\(bytes(capacity)) card") }
            if let reel = card.reelName { facts.append("reel \(escape(reel))") }
            facts.append(escape(card.day.label))
            if let assigned = card.assignedAt { facts.append("assigned \(escape(date(assigned)))") }
            html += "<p class=\"sub\">\(facts.joined(separator: " · "))</p>\n"
            html += "<table><tr><th>Copy</th><th>Drive</th><th>Result</th><th>Started</th>"
                + "<th class=\"num\">Time</th><th class=\"num\">Speed</th><th class=\"num\">Verified</th></tr>\n"
            for copy in card.copies {
                let good = copy.state == "Verified"
                var result = "<span class=\"\(good ? "ok" : "bad")\">\(escape(copy.state))</span>"
                if let check = copy.hashCheck {
                    result += "<br><span class=\"note\">\(check.matched) of \(check.total) match the card"
                        + (check.mismatched > 0 ? ", \(check.mismatched) differ" : "")
                        + (check.missing > 0 ? ", \(check.missing) missing" : "") + "</span>"
                }
                var place = "<span class=\"note\">Folder: </span><span class=\"mono\">\(escape(copy.folder))</span>"
                if let manifest = copy.manifestPath {
                    place += "<br><span class=\"note\">Manifest: </span><span class=\"mono\">\(escape(manifest))</span>"
                }
                if let mhl = copy.ascMHLPath {
                    place += "<br><span class=\"note\">ASC MHL: </span><span class=\"mono\">\(escape(mhl))</span>"
                }
                let speed = copy.averageBytesPerSecond.map { bytes(Int64($0)) + "/s" } ?? ""
                // The paths get a line of their own, under the copy's figures.
                html += "<tbody class=\"row\"><tr class=\"main\"><td>\(escape(copy.role))</td><td>\(escape(copy.drive))</td>"
                    + "<td>\(result)</td><td>\(escape(date(copy.startedAt)))</td>"
                    + "<td class=\"num\">\(duration(copy.durationSeconds))</td><td class=\"num\">\(escape(speed))</td>"
                    + "<td class=\"num\">\(copy.verifiedCount) of \(copy.fileCount)</td></tr>"
                    + "<tr class=\"paths\"><td></td><td colspan=\"6\">\(place)</td></tr></tbody>\n"
            }
            html += "</table>\n"
            if let reread = card.cardReread {
                html += "<p class=\"row\"><b>Card re-read:</b> \(reread.matched) of \(reread.total) match "
                    + "<span class=\"note\">(\(escape(reread.state)))</span></p>\n"
            }
            let failures = card.copies.flatMap { copy in copy.failures.map { (copy.drive, $0) } }
                + (card.cardReread?.failures.map { ("Card re-read", $0) } ?? [])
            if !failures.isEmpty {
                html += "<h3 class=\"bad\">Files that need attention</h3><table><tr><th>Where</th><th>File</th><th>Problem</th></tr>\n"
                for (place, failure) in failures {
                    html += "<tr class=\"row\"><td>\(escape(place))</td><td class=\"mono\">\(escape(failure.relativePath))</td>"
                        + "<td>\(escape(failure.message))</td></tr>\n"
                }
                html += "</table>\n"
            }
        }

        let clips = report.cards.flatMap { card in card.clips.map { (card.slot, $0) } }
        if !clips.isEmpty {
            let showsThumbs = !thumbnails.isEmpty
            html += "<h2>Clips</h2><table><tr>" + (showsThumbs ? "<th></th>" : "")
                + "<th>Card</th><th>Clip</th><th class=\"num\">Size</th><th class=\"num\">Duration</th><th>Codec</th>"
                + "<th>Resolution</th><th class=\"num\">fps</th><th>Start TC</th></tr>\n"
            for (slot, clip) in clips {
                let resolution = clip.width.flatMap { w in clip.height.map { "\(w) × \($0)" } } ?? ""
                let fps = clip.frameRate.map { String(format: $0.rounded() == $0 ? "%.0f" : "%.3f", $0) } ?? ""
                html += "<tr class=\"row\">"
                if showsThumbs {
                    html += "<td>" + (thumbnails["\(slot)/\(clip.path)"].map { "<img class=\"thumb\" src=\"\($0)\" alt=\"\">" } ?? "") + "</td>"
                }
                html += "<td>\(escape(slot))</td><td class=\"mono\">\(escape(clip.path))</td>"
                    + "<td class=\"num\">\(bytes(clip.sizeBytes))</td><td class=\"num\">\(duration(clip.durationSeconds))</td>"
                    + "<td>\(escape(clip.codec ?? ""))</td><td>\(resolution)</td><td class=\"num\">\(fps)</td>"
                    + "<td class=\"mono\">\(escape(clip.startTimecode ?? ""))</td></tr>\n"
            }
            html += "</table>\n"
        }
        for note in report.notes { html += "<p class=\"note row\">\(escape(note))</p>\n" }
        html += "<footer class=\"row\">\(escape(report.generator)) · \(escape(date(report.createdAt)))</footer>\n</body></html>\n"
        return html
    }
}

// MARK: - PDF

/// Makes a PDF from the report's HTML with WebKit, so the two always match. WebKit draws the
/// page as one tall sheet; it is cut into US Letter pages between rows.
@MainActor
enum ReportPDF {
    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Bool, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(false)
        }
        func finish(_ ok: Bool) {
            done?.resume(returning: ok)
            done = nil
        }
    }

    static let page = CGSize(width: 612, height: 792)
    static let margin: CGFloat = 36

    static func make(html: String) async -> Data? {
        let width = page.width - 2 * margin
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: page.height))
        let loader = Loader()
        web.navigationDelegate = loader
        let loaded = await withCheckedContinuation { continuation in
            loader.done = continuation
            web.loadHTMLString(html, baseURL: nil)
        }
        guard loaded else { return nil }
        // The report's own padding is for the screen; the PDF has page margins.
        _ = try? await web.evaluateJavaScript("document.body.style.padding = '0'")
        let height = (try? await web.evaluateJavaScript("document.documentElement.scrollHeight") as? Double) ?? Double(page.height)
        let bottoms = (try? await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('.row')).map(e => e.getBoundingClientRect().bottom + window.scrollY)"
        ) as? [Double]) ?? []
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: width, height: max(1, height))
        guard let tall = try? await web.pdf(configuration: configuration) else { return nil }
        return paginate(tall, contentHeight: CGFloat(height), breaks: bottoms.map { CGFloat($0) }.sorted())
    }

    /// Cuts one tall PDF page into pages, each ending after the last row that fits.
    static func paginate(_ data: Data, contentHeight: CGFloat, breaks: [CGFloat]) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              let tall = document.page(at: 1) else { return nil }
        let box = tall.getBoxRect(.mediaBox)
        let usable = page.height - 2 * margin
        let output = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }
        var top: CGFloat = 0
        while top < min(contentHeight, box.height) - 0.5 {
            let limit = top + usable
            let cut = breaks.last { $0 > top + 1 && $0 <= limit } ?? min(limit, box.height)
            let sliceHeight = cut - top
            context.beginPDFPage(nil)
            context.saveGState()
            context.clip(to: CGRect(x: margin, y: page.height - margin - sliceHeight, width: box.width, height: sliceHeight))
            // The tall page's origin is its bottom left; move the slice to the top margin.
            context.translateBy(x: margin, y: page.height - margin - box.height + top)
            context.drawPDFPage(tall)
            context.restoreGState()
            context.endPDFPage()
            top = cut
        }
        context.closePDF()
        return output as Data
    }
}

// MARK: - Writing

/// Where a project's reports go on a drive, and writing them there.
enum ReportWriter {
    static let folderName = "_Reports"
    /// More clips than this and the report has no thumbnails.
    static let thumbnailLimit = 400

    static let clipExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mxf", "mts", "m2ts", "avi", "mkv", "insv", "lrv",
        "r3d", "braw", "ari", "arx", "crm", "dng", "mpg", "3gp",
    ]
    /// Formats AVFoundation might read. The rest are listed with blank cells.
    static func avFoundationReads(_ ext: String) -> Bool {
        ["mov", "mp4", "m4v", "mxf", "mts", "m2ts", "avi", "mpg", "3gp", "insv", "lrv"].contains(ext.lowercased())
    }

    static func isClip(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.hasPrefix("._") else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        guard clipExtensions.contains(ext) else { return false }
        // ARRIRAW and CinemaDNG are a file per frame, which would swamp the table: only a
        // sequence's first frame (numbered 0 or 1) is listed.
        if ext == "ari" || ext == "dng" {
            return name.range(of: #"[._]0*[01]\.(ari|dng)$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        return true
    }

    /// "2026-12-06 Day 01"
    static func dayFolderName(_ day: ShootingDay) -> String {
        IngestProject.sanitize(IngestProject.dateFormatter.string(from: day.date) + " " + day.label)
    }

    /// The `_Reports` folder for a project on a drive: beside the project's card folders,
    /// never inside one. Tried in turn until one no card folder of the project could be, or
    /// contain: Project/_Reports, then _Reports/Project, then VeriCopy Reports/Project.
    static func reportsFolder(for project: IngestProject, on destination: IngestDestination) -> URL? {
        let name = IngestProject.sanitize(project.name)
        let candidates = [[name, folderName], [folderName, name], ["VeriCopy Reports", name]]
        let chosen = candidates.first { candidate in
            !project.cameras.contains { camera in collides(pattern(project, camera: camera), with: candidate) }
        }
        return chosen?.reduce(destination.rootURL) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// A camera's card folder as a pattern: names fixed by the project, or any name.
    private enum Part {
        case exactly(String)
        case anyName
        case startingWith(String)
        case date
    }

    private static func pattern(_ project: IngestProject, camera: Camera) -> [Part] {
        project.folderTemplate.map { token in
            switch token {
            case .project: return .exactly(IngestProject.sanitize(project.name))
            case .camera: return .exactly(IngestProject.sanitize(camera.label))
            case .card: return .startingWith(IngestProject.sanitize(camera.cardPrefix.trimmingCharacters(in: .whitespaces)))
            case .reel, .day: return .anyName
            case .date: return .date
            }
        }
    }

    private static func matches(_ part: Part, _ name: String) -> Bool {
        switch part {
        case .exactly(let fixed): return fixed.caseInsensitiveCompare(name) == .orderedSame
        case .anyName: return true
        case .startingWith(let prefix): return name.lowercased().hasPrefix(prefix.lowercased())
        case .date: return name.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        }
    }

    /// Whether a card folder could be the reports folder, sit inside it, or hold it.
    private static func collides(_ card: [Part], with reports: [String]) -> Bool {
        let shared = min(card.count, reports.count)
        return zip(card.prefix(shared), reports.prefix(shared)).allSatisfy { matches($0, $1) }
    }

    /// Writes `base`.json, .html and .pdf into `folder`, replacing VeriCopy's own earlier
    /// report of the same name. Returns the PDF's path, or the HTML's if there is no PDF.
    @MainActor
    static func write(_ report: OffloadReport, html: String, pdf: Data?, to folder: URL, base: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let name = IngestProject.sanitize(base)
        try encoder.encode(report).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
        let htmlURL = folder.appendingPathComponent(name + ".html")
        try Data(html.utf8).write(to: htmlURL, options: .atomic)
        guard let pdf else { return htmlURL }
        let pdfURL = folder.appendingPathComponent(name + ".pdf")
        try pdf.write(to: pdfURL, options: .atomic)
        return pdfURL
    }

    /// The logo picked in Project Settings, as a PNG data URI.
    static func logoDataURI(_ path: String?) -> String? {
        guard let path, let image = NSImage(contentsOfFile: path),
              let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    /// Fills in each clip from the primary copy, and makes thumbnails if asked. In the
    /// background, at low priority. Never fails: what can't be read is left blank.
    static func describeClips(_ report: OffloadReport, folders: [String: URL],
                              thumbnails wanted: Bool) async -> (OffloadReport, [String: String]) {
        var report = report
        var thumbnails: [String: String] = [:]
        let clipCount = report.cards.reduce(0) { $0 + $1.clips.count }
        let makeThumbnails = wanted && clipCount <= thumbnailLimit
        if wanted && clipCount > thumbnailLimit {
            report.notes.append("No thumbnails: this report lists \(clipCount) clips, more than the \(thumbnailLimit) "
                + "a report shows thumbnails for.")
        }
        for c in report.cards.indices {
            guard let folder = folders[report.cards[c].slot] else { continue }
            for k in report.cards[c].clips.indices {
                let clip = report.cards[c].clips[k]
                let url = folder.appendingPathComponent(clip.path)
                report.cards[c].clips[k] = await ClipReader.read(clip, at: url)
                if makeThumbnails, let thumb = await ClipReader.thumbnail(url) {
                    thumbnails["\(report.cards[c].slot)/\(clip.path)"] = thumb
                }
            }
        }
        return (report, thumbnails)
    }
}
