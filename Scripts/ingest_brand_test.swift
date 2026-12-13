// Card layouts from every camera brand, through the real detection, scan, copy, verify and
// backup code. Part of Scripts/run_ingest_test.sh.
//
// The card and both drives are exFAT disk images, and every folder on them is first looked up
// in lowercase. exFAT ignores case and macOS then reports that spelling, which is how a Sony
// card's PRIVATE folder was once skipped; doing it to every folder is the worst case for all.

import Foundation
import VeriCopyCore

struct CardLayout {
    let brand: String
    let files: [String]
}

extension IngestTest {
    static let brandLayouts: [CardLayout] = [
        CardLayout(brand: "Sony Alpha and FX3 (XAVC S)", files: [
            "PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/M4ROOT/CLIP/C0001M01.XML", "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG",
            "PRIVATE/M4ROOT/MEDIAPRO.XML", "PRIVATE/SONY/SONYCARD.IND", "DCIM/100MSDCF/DSC00001.ARW", "AVF_INFO/AVIN0001.BNP"]),
        CardLayout(brand: "Sony FX6, FX9 and Venice (XAVC-I)", files: [
            "XDROOT/Clip/A001C001.MXF", "XDROOT/Clip/A001C001M01.XML", "XDROOT/CUEUP.XML", "XDROOT/DISCMETA.XML", "XDROOT/MEDIAPRO.XML"]),
        CardLayout(brand: "Sony XDCAM EX", files: ["BPAV/CLPR/725_0001_01/725_0001_01.MP4", "BPAV/CLPR/725_0001_01/725_0001_01.SMI", "BPAV/MEDIAPRO.XML"]),
        CardLayout(brand: "Sony consumer MP4", files: ["MP_ROOT/101ANV01/MAH00001.MP4"]),
        CardLayout(brand: "AVCHD (Sony, Panasonic, Canon)", files: [
            "PRIVATE/AVCHD/BDMV/STREAM/00000.MTS", "PRIVATE/AVCHD/BDMV/CLIPINF/00000.CPI", "PRIVATE/AVCHD/BDMV/INDEX.BDM"]),
        CardLayout(brand: "Canon EOS", files: ["DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/MVI_0002.MP4", "DCIM/CANONMSC/M0100.CTG", "DCIM/EOSMISC/M0100.CTG"]),
        CardLayout(brand: "Canon Cinema EOS (XF-AVC, raw)", files: [
            "CONTENTS/CLIPS001/INDEX.MIF", "CONTENTS/CLIPS001/AA0001/AA000101.MXF", "CONTENTS/CLIPS001/AA0001/AA000101.XML",
            "CONTENTS/CLIPS001/A001C001/A001C001.CRM"]),
        CardLayout(brand: "Nikon", files: ["DCIM/100NIKON/DSC_0001.NEF", "DCIM/100NIKON/DSC_0002.NEV", "DCIM/100NIKON/A001_C001.R3D", "NCFL/NCFLIST.DAT"]),
        CardLayout(brand: "Fujifilm", files: ["DCIM/100_FUJI/DSCF0001.RAF", "DCIM/100_FUJI/DSCF0002.MOV"]),
        CardLayout(brand: "Panasonic Lumix", files: ["DCIM/100_PANA/P1000001.RW2", "DCIM/100_PANA/P1000002.MOV", "PRIVATE/PANA_GRP/001RAQAM/A001C001.MOV", "AD_LUMIX/CAMSET/SET.DAT"]),
        CardLayout(brand: "Panasonic P2 and VariCam", files: ["CONTENTS/CLIP/0001AB.XML", "CONTENTS/VIDEO/0001AB.MXF", "CONTENTS/AUDIO/0001AB00.MXF", "LASTCLIP.TXT"]),
        CardLayout(brand: "Leica, Sigma, OM System, Pentax", files: ["DCIM/100LEICA/L1000001.DNG", "DCIM/100SIGMA/SDIM0001.DNG", "DCIM/100OMSYS/P1010001.ORF", "DCIM/100_0101/IMGP0001.PEF"]),
        CardLayout(brand: "Sigma fp (CinemaDNG)", files: ["CINEMA/A001_001/A001_001_000001.DNG", "DCIM/100SIGMA/SDIM0001.MOV"]),
        CardLayout(brand: "Blackmagic (files at the top)", files: ["A001_12080930_C001.braw", "A001_12080930_C001.sidecar", "A001_12080945_C002.braw"]),
        CardLayout(brand: "Blackmagic (ProRes at the top)", files: ["A001_12080930_C001.mov"]),
        CardLayout(brand: "Blackmagic (CinemaDNG folders)", files: ["BMPCC_1_2026-12-08_C0000/BMPCC_C0000_000001.dng", "BMPCC_1_2026-12-08_C0000/BMPCC_C0000.wav"]),
        CardLayout(brand: "RED", files: ["A001_1208AB.RDM/A001_C001_1208AB.RDC/A001_C001_1208AB_001.R3D", "A001_1208AB.RDM/A001_C001_1208AB.RDC/A001_C001_1208AB.RMD", "digital_magazine.bin"]),
        CardLayout(brand: "ARRI ALEXA 35 (MXF)", files: ["A_0001_12NR/A_0001C001_261208_104800_a12NR.mxf", "A_0001_12NR/A_0001_12NR.ale", "A_0001_12NR/A_0001_12NR.bin"]),
        CardLayout(brand: "ARRI ALEXA Mini and AMIRA", files: ["A001R1AB/A001C001_261208_R1AB.mov", "A001R1AB/A001R1AB.ale"]),
        CardLayout(brand: "ARRI (ARRIRAW sequences)", files: ["A002R1AB/A002C001_261208_R1AB/A002C001_261208_R1AB.0000001.ari", "A002R1AB/A002C001_261208_R1AB/A002C001_261208_R1AB.wav"]),
        CardLayout(brand: "DJI (drone, Osmo, Ronin)", files: ["DCIM/DJI_001/DJI_20261208_0001_D.MP4", "DCIM/DJI_001/DJI_20261208_0001_D.LRF", "MISC/THM/DJI_0001.THM"]),
        CardLayout(brand: "GoPro", files: ["DCIM/100GOPRO/GX010001.MP4", "DCIM/100GOPRO/GL010001.LRV", "MISC/version.txt", "Get_started_with_GoPro.url"]),
        CardLayout(brand: "Insta360", files: ["DCIM/Camera01/VID_20261208_00_001.insv", "DCIM/Camera01/LRV_20261208_01_001.lrv", "DCIM/fileinfo_list.list"]),
        CardLayout(brand: "Z CAM", files: ["DCIM/100ZCAME/ZCAM0001.MOV"]),
        CardLayout(brand: "Kinefinity", files: ["KINE-A001-C001-261208/KINE-A001-C001-261208.mov", "KINE-A001-C001-261208/KINE.txt"]),
        CardLayout(brand: "JVC", files: ["SD_VIDEO/PRG001/MOV001.MOD", "SD_VIDEO/PRG001/MOV001.MOI", "EXTMOV/EMG001/EXT0001.MTS"]),
        CardLayout(brand: "JVC ProHD", files: ["DCIM/100JVCSO/PIC_0001.JPG", "PRIVATE/JVC/CQAV/PRG001/ABC0001.MOV"]),
        CardLayout(brand: "Unknown future camera", files: ["NEWCAM/REEL_01/CLIP0001.MP4", "NEWCAM/données/é-clip 日本.MP4", "NEWCAM/REEL_01/EMPTY.IDX"]),
    ]

    @discardableResult
    static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// A folder's files as the disk spells them, read with plain readdir so it shares nothing
    /// with the scanner being tested.
    static func filesOnDisk(_ path: String, prefix: String = "") -> [String] {
        guard let dir = opendir(path) else { return [] }
        defer { closedir(dir) }
        var found: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name.hasPrefix(".") { continue }
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            if entry.pointee.d_type == DT_DIR {
                found += filesOnDisk(path + "/" + name, prefix: relative)
            } else {
                found.append(relative)
            }
        }
        return found
    }

    /// Looks every folder up in lowercase before anything else does.
    static func lookUpInLowercase(_ root: URL, files: [String]) {
        for file in files {
            var path = root.path
            for part in file.split(separator: "/").dropLast() {
                path += "/" + part.lowercased()
                var info = stat()
                _ = lstat(path, &info)
            }
        }
    }

    static func runBrandMatrix(_ coordinator: ProjectCoordinator, base: URL, cardFormat: String, driveFormat: String) async {
        print("-- every camera brand (\(cardFormat) card, \(driveFormat) drives, worst-case folder spelling)")
        let base = base.appendingPathComponent("\(cardFormat)-\(driveFormat)")
        try! FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let fm = FileManager.default
        let names = ["card", "primary", "backup"]
        let mounts = names.map { base.appendingPathComponent("disk-\($0)") }
        func attach() -> Bool {
            zip(names, mounts).allSatisfy { name, mount in
                try? fm.createDirectory(at: mount, withIntermediateDirectories: true)
                return hdiutil(["attach", base.appendingPathComponent("\(name).dmg").path, "-nobrowse", "-mountpoint", mount.path])
            }
        }
        func detach() { for mount in mounts { hdiutil(["detach", mount.path, "-force"]) } }
        let layouts = ["ExFAT": "MBRSPUD", "MS-DOS FAT32": "MBRSPUD", "UDF": "NONE"]
        let created = names.allSatisfy {
            hdiutil(["create", "-size", "64m", "-fs", $0 == "card" ? cardFormat : driveFormat,
                     "-layout", layouts[$0 == "card" ? cardFormat : driveFormat] ?? "GPTSPUD", "-volname", $0.uppercased(),
                     base.appendingPathComponent("\($0).dmg").path])
        }
        guard created, attach() else {
            check(false, "test disks could be made")
            return
        }
        defer { detach() }

        func cardRoot(_ index: Int) -> URL { mounts[0].appendingPathComponent("B\(index)", isDirectory: true) }
        var written: [String: Data] = [:]
        for (index, layout) in brandLayouts.enumerated() {
            for file in layout.files {
                let data = file.hasSuffix("EMPTY.IDX") ? Data() : randomData(3000)
                written["\(index)/\(file)"] = data
                write(data, to: cardRoot(index).appendingPathComponent(file))
            }
        }
        let contents = written
        detach()
        guard attach() else { check(false, "test disks remount"); return }
        for (index, layout) in brandLayouts.enumerated() { lookUpInLowercase(cardRoot(index), files: layout.files) }

        for (index, layout) in brandLayouts.enumerated() {
            let root = cardRoot(index)
            let label = "B\(index)"
            let onCard = Set(filesOnDisk(root.path))
            let slotID = await MainActor.run { () -> UUID in
                QueueViewModel.shared.alertMessage = nil
                var project = IngestProject(name: "Brand \(label)", shootDate: Date(), algorithm: .sha256, verification: .perFile)
                project.startOnAssign = true
                project.addDestination(IngestDestination(role: .primary, name: "P", rootPath: mounts[1].path))
                project.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: mounts[2].path))
                project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
                coordinator.addProject(project)
                let slot = project.cameras[0].slots[0]
                coordinator.assign(detected(root, name: label), toSlot: slot.id)
                return slot.id
            }
            _ = await waitUntil(20) {
                guard let slot = coordinator.context(ofSlot: slotID)?.slot else { return true }
                return slot.legs.allSatisfy { $0.state == .verified || $0.state.isFailed || $0.state == .held }
                    || (QueueViewModel.shared.alertMessage != nil && !QueueViewModel.shared.queueActive)
            }
            await MainActor.run {
                guard let (project, camera, slot) = coordinator.context(ofSlot: slotID) else { return }
                var problems: [String] = []
                if onCard.count != layout.files.count { problems.append("test card has \(onCard.count) files") }
                for destination in project.destinations {
                    let folder = project.cardFolder(on: destination, camera: camera, slot: slot)
                    let manifest = project.manifestName(for: slot)
                    let copied = Set(filesOnDisk(folder.path)).subtracting([manifest])
                    // Same files, and the same spelling the camera used.
                    let missing = layout.files.filter { !copied.contains($0) && !copied.contains($0.decomposedStringWithCanonicalMapping) }
                    if copied.count != layout.files.count || !missing.isEmpty {
                        problems.append("\(destination.name): \(copied.count)/\(layout.files.count) files, not found: \(missing.joined(separator: ", "))")
                    }
                    for file in layout.files where (try? Data(contentsOf: folder.appendingPathComponent(file))) != contents["\(index)/\(file)"] {
                        problems.append("\(destination.name): contents differ: \(file)")
                    }
                }
                if !coordinator.isSafeToFormat(slotID: slotID) {
                    problems.append("not safe to format: \(slot.legs.map { "\($0.state) \($0.note ?? "") \($0.failures.map(\.relativePath))" })")
                }
                if let alert = QueueViewModel.shared.alertMessage { problems.append("alert: \(alert)") }
                check(problems.isEmpty, "\(layout.brand): all \(layout.files.count) files copied, verified, backed up",
                      detail: problems.joined(separator: "; "))
                let top = layout.files.map { String($0.split(separator: "/")[0]) }
                // A camera nobody has heard of is offered because it is removable media.
                check(layout.brand.hasPrefix("Unknown") ? CardDetection.offersAsCard(names: top, removable: true, diskImage: false)
                        : CardDetection.looksLikeCard(top),
                      "\(layout.brand): recognised as a camera card")
            }
        }
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
    }
}
