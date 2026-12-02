# Claude Code prompt: VeriCopy "Visual Ingest" mode

Paste everything below the line into Claude Code, run from the root of the VeriCopy repo (the `TeraCopy Replacement` folder). Or save this file in the repo and tell Claude Code: *"Read VISUAL_INGEST_PROMPT.md and do what it says."*

---

## The task

Add a second main-window mode to VeriCopy called **Visual Ingest**. Turn it on in Settings. Classic mode stays the default and must work exactly as it does today.

In Visual Ingest, I create a **project** and say how many cameras I'm pulling from and how many cards each one has. I also pick a primary drive and one or more backup drives. The window then shows a board: cards on the left, the primary drive in the middle, backups on the right. Lines between them show data moving as each card is copied and verified to every drive.

**The most important rule:** Visual Ingest is a layer on top of the existing toolset. It does not copy anything itself. Every copy it starts is an ordinary `TransferJob`, created through `QueueViewModel` and run by the existing `TransferEngine`. So every copy gets the same verification, partial-file safety, conflict handling, free-space check, notifications, keep-awake and When Done behaviour as a job built by hand. The jobs also show in the classic job list.

I'm still learning Swift. Work in small steps, and at the end explain what you built and why in plain language, including any SwiftUI or Combine pattern I might not know.

## Before writing code

1. Create a branch called `visual-ingest`. Don't commit to `main`.
2. Read these files fully. Every design decision below depends on them:
   - `README.md`, for what the app promises (verification, safety, the queue)
   - `Sources/VeriCopy/QueueViewModel.swift`: the serial queue. Note `newJob(select:)`, `startQueue(startingWith:only:)`, `drainQueuedJobs()`, `hasPendingWork`, `heldBackJobIDs`, `cancelJob(_:)` and `endQueueRun()`.
   - `Sources/VeriCopy/TransferJob.swift`: note `persistsSettings`, `addSources(_:)` (it scans asynchronously), `destination`, `state`, `summary`, `items`, `statusCounts`, `unverifiedFileCount`, `progressFraction`, `speedBytesPerSecond`, `etaText` and `exportChecksums()`.
   - `Sources/VeriCopy/ContentView.swift`, `MainToolbar.swift`, `AppCommands.swift` (including `QueueStatusMonitor`), `SettingsView.swift`, `StatusStyle.swift`, `MenuBarView.swift`, `VeriCopyApp.swift`
   - `Sources/VeriCopyCore/Models.swift`, `ChecksumManifest.swift`, `Hashing.swift`, `VolumeCapabilities.swift`, and `TransferEngine.systemAvailableCapacity(at:)`
   - `Scripts/run_queue_test.sh` and `Scripts/queue_test.swift`, to see how the app layer is tested headlessly
3. Check whether the app is sandboxed (look at `Resources/Info.plist`, `Scripts/build_app.sh`, and any entitlements). If it isn't, store drive locations as plain paths plus the volume UUID. If it is, use security-scoped bookmarks. Tell me which you found.
4. Before coding, give me a short plan listing the new files and every change to an existing file. If anything in this prompt contradicts the code, say so and suggest a fix.

## Hard rules

- **Do not change `Sources/VeriCopyCore/TransferEngine.swift` or the copy, verify or hash logic.** If you think you need to, stop and ask.
- Classic mode must behave exactly as before. All existing tests must still pass.
- Only one job runs at a time. That is how the queue works, and the board must reflect it. Don't try to run legs in parallel.
- **Never assign a card on your own and never read a card before I assign it.** Detecting a card may list its top-level folder names and read volume capacity. Nothing more. This matches how the FTP server never starts on its own.
- Never format, erase or delete anything on a card or drive. "Safe to format" is a label only.
- Don't touch the local API (`Sources/VeriCopy/API/`), except where needed so it keeps compiling.
- No new package dependencies. macOS 14 minimum, as in `Package.swift`.
- Use the existing `StatusColor`, `failureSymbolName` and `WarningSymbol`. Status is never shown by colour alone: every state also gets a symbol or words.
- Respect `@Environment(\.accessibilityReduceMotion)`.

## Concepts and data model

Put new app-layer code in `Sources/VeriCopy/Ingest/`.

- **IngestProject**: `id`, `name`, `shootDate`, `cameras: [Camera]`, `destinations: [IngestDestination]` (exactly one `.primary`, then `.backup(1…3)`), `backupSource: BackupSource`, `folderTemplate`, `algorithm: HashAlgorithm`, `verification: VerificationPolicy`, `writeManifests: Bool` (default true), `startOnAssign: Bool` (default true), `createdAt`.
- **Camera**: `id`, `label` ("A-cam"), `model` ("Canon R5C"), `cardPrefix` ("A"), `slots: [CardSlot]`, and an optional learned folder signature (see card detection).
- **CardSlot**: `id`, `label` (prefix plus a 3-digit index: A001, A002…), the assigned card's identity (volume UUID, volume name, used bytes) once assigned, and its `legs`.
- **IngestDestination**: `id`, `role`, display name, root path (or bookmark), volume UUID.
- **Leg**: one card going to one destination. `state` is one of `.notStarted`, `.waitingForDrive`, `.waitingForCard`, `.queued`, `.running`, `.verified`, `.failed(count)`, `.held`, `.cancelled`, `.interrupted`. Also: the `TransferJob.id` it is using (runtime only), the file counts, `finishedAt` and the manifest path.
- **BackupSource**: `.primaryCopy` (the default; backups read from the verified primary copy, so the card can come out sooner) or `.card` (every leg reads the card).
- **Folder template**: tokens `{Project}/{Date}/{Camera}/{Card}`, with the date as `yyyy-MM-dd`. Sanitize names for the filesystem (replace `/` and `:`). Example: `Working SSD/Riverwalk Brand Film/2026-12-06/A-cam/A001/`.

**Persistence:** save projects and leg outcomes as JSON (Codable) at `~/Library/Application Support/VeriCopy/projects.json`, next to `api-config.json`. The classic job list is still not saved, which is fine. On launch, any leg that was `.queued` or `.running` becomes `.interrupted`, with a **Re-queue** action. Write the file atomically.

## ProjectCoordinator: how legs become jobs

Create a `@MainActor final class ProjectCoordinator: ObservableObject` singleton, in the same style as `FTPCoordinator`, `PowerCoordinator` and `APICoordinator`. Start it in `AppDelegate.applicationDidFinishLaunching`. It owns the projects and turns legs into jobs.

### Assigning a card starts the primary leg

1. Sources: the card volume's **visible top-level entries** (DCIM, CLIPS001, PRIVATE, MISC and so on). Use these, not the volume root. Skip hidden entries and system folders: `.Spotlight-V100`, `.Trashes`, `.fseventsd`, `System Volume Information`, and `._*`. Two reasons:
   - The volume root contains hidden system folders that often fail to scan and would raise a scan-error alert.
   - Because `SourceScanner` names each relative path after its top-level folder, the copy lands as `…/A001/CLIPS001/…`, exactly as the camera wrote it. Resolve and Premiere need that structure.
2. Destination: the template path on the primary drive. Create it with `FileManager.createDirectory(withIntermediateDirectories: true)`.
3. Create the job with `queue.newJob(select: false)`, then:
   - **Set `job.persistsSettings = false` first.** Otherwise the `didSet` on `algorithm` and `verification` rewrites the user's saved defaults.
   - Set `name = "\(project.name) · \(slot.label) → \(destination.name)"`, `mode = .copy`, `algorithm`, `verification` and `destination`.
   - Call `addSources(_:)`.
4. If `startOnAssign` is on and `!queue.queueActive`, call `queue.startQueue()`. If the queue is already running, do nothing. The job joins by itself: `drainQueuedJobs()` picks up new ready jobs, and `hasPendingWork` makes the run wait while a job is still scanning. Explain this to me in your final summary. It's why no queue changes are needed.

### When a leg's job finishes

Watch each leg's job, for example with Combine on `job.$state`. When it reaches `.finished`, the leg is **verified** only if all of these hold:

- `summary.cancelled == false`
- `summary.failed == 0`
- `summary.fatalError == nil`
- `verification != .off`
- `job.unverifiedFileCount == 0`

Then:

- **If `writeManifests` is on and the leg verified**, write `ChecksumManifest.build(from: job.items, algorithm:)` to `<card folder>/VeriCopy-<Card>.<algorithm.manifestExtension>`. Confirm that the manifest's paths are relative to the job's destination root, so `shasum -c` works from inside the card folder.
- **If the primary leg verified**, create the backup legs' jobs:
  - With `.primaryCopy`, the sources are the top-level entries of the primary card folder, excluding the VeriCopy manifest file.
  - With `.card`, the sources are the card again. If the card isn't mounted, the leg becomes `.waitingForCard`.
  - If a backup drive isn't mounted, that leg becomes `.waitingForDrive`. Create its job when the drive appears. Other legs aren't held up.
- **If the primary leg failed**, its backups become `.held`. A bad copy never spreads. The inspector offers two actions:
  - **Retry Failed Files.** For each failed item, create one job whose destination is the primary card folder plus the item's parent directory and whose only source is that file's URL. This keeps the folder structure and avoids conflicts, because failed partials are already cleaned up. Do **not** use `runAgain`: it would re-copy everything and prompt a conflict for every existing file.
  - **Back Up the N Verified Files.** Release the hold. The card stays "not safe to format" until a retry succeeds.
- **Hash-chain check.** Keep the primary leg's `relativePath → checksum` map, then compare each backup leg's checksums against it. A match proves the backup equals the card, not just the primary. A mismatch fails that leg with a clear message. After a relaunch, read the map back from the primary's manifest file.
- **Safe to format** means every leg is verified, the hash chain matches, and nothing failed.
- **Eject** is allowed when no queued or running leg reads from the card. Use `NSWorkspace.shared.unmountAndEjectDevice(at:)`. With `.primaryCopy` that's as soon as the primary leg finishes. Show "Done reading — you can eject it" and "Safe to format" as two separate statuses.

### Staying in sync with classic mode

Watch `queue.$jobs`. If I remove or cancel a project's job in classic mode, its leg goes back to `.notStarted` or `.cancelled` with a Re-queue action.

Removing a project asks first. Then it cancels that project's unfinished jobs with `cancelJob(_:)` and forgets the project. It never deletes files.

## Card detection: CardWatcher

- Listen for `NSWorkspace.didMountNotification`, `willUnmountNotification` and `didUnmountNotification`. Use `FileManager.mountedVolumeURLs(includingResourceValuesForKeys:options: .skipHiddenVolumes)` with:
  - `volumeIsRemovableKey`, `volumeIsEjectableKey`, `volumeIsInternalKey`, `volumeIsLocalKey`
  - `volumeNameKey`, `volumeUUIDStringKey`
  - `volumeTotalCapacityKey`, `volumeAvailableCapacityKey`
- A **camera card** is a removable or ejectable, non-internal, local volume with at least one of these at the top level: `DCIM`, `PRIVATE`, `CLIPS*`, `XDROOT`, `AVCHD`. Make the list easy to extend.
- Suggest a slot without assigning it:
  - A card whose volume UUID matches an assigned slot goes back to that slot.
  - Otherwise, use the next empty slot of the camera whose learned folder signature matches. Learn the signature from the first card I assign to that camera.
  - Otherwise, use the first empty slot.
- Only active in Visual Ingest mode, and only when Settings ▸ General ▸ "Notice camera cards when they're inserted" is on.

## UI spec

The approved mockups are in a design file I'll show you separately. Everything you need from them is described here.

### Settings ▸ General (new first tab in `SettingsView`'s TabView)

- **Main window** picker with radio rows:
  - **Classic queue**: "The job list with per-file results and statistics."
  - **Visual ingest**: "Projects, cameras and cards, drawn flowing to your primary drive and backups."
  - Store it in `@AppStorage("interfaceMode")` (`classic` | `visual`), defaulting to `classic`.
  - Footer: "Both run the same queue. Every copy a project makes is an ordinary job, so it shows in the classic list too. Switching never interrupts a running queue."
- **Cards**: a toggle, "Notice camera cards when they're inserted" (`@AppStorage("cardDetectionEnabled")`, default on). Footer: what counts as a card, and that VeriCopy reads nothing until you assign it.
- **Motion**: a toggle, "Animate data moving between drives" (`@AppStorage("ingestAnimation")`, default on). Footer: "Off automatically when Reduce Motion is on."
- Keep the 520 pt width. Grow the height only if needed.
- Also add a View menu item that switches the mode (in `AppCommands.swift`). Don't reuse ⌘1 or ⌘2, which already switch between the file list and statistics.

### ContentView

If `interfaceMode == .visual`, show `VisualIngestView`; otherwise show today's `NavigationSplitView`, unchanged.

Keep the same toolbar in both modes: `QueueTransportControls`, `CompletionMenu` and the version subtitle. In visual mode, replace `ViewModePicker` with a **Board | Files** segmented control:

- **Board** is the board.
- **Files** shows the existing `JobDetailView` for the selected card's current or most recent leg job. Reuse it; don't rebuild the file table.

### VisualIngestView

A `NavigationSplitView`.

**Sidebar**

- **Projects**: one row per project with a small progress ring and a subtitle such as "Copy 7 of 12 · 71%", "Waiting for cards", "6 cards safe to format", or "1 file failed on B002" (with the failure symbol).
- **Cards in readers**: detected cards, with a status dot and line: "Not assigned · drag onto a slot", "A002 · done reading, eject ok", or "D001 · keep inserted to retry". Unassigned cards can be dragged.
- A **New Project** button at the bottom and in the toolbar.

**Detail: ProjectBoardView, top to bottom**

1. **Header.** Project name (22 pt bold). A subtitle like "Shot Dec 6, 2026 · 3 cameras · 4 cards · 472 GB of footage · SHA-256, verify each file". A small legend: "Each card's bar, left to right: Primary · Backup 1 · Backup 2", plus status keys for Copying, Verifying, Verified, Failed and Held. A **Project Settings…** button that reopens the project sheet. Cameras, slots and backups can be added at any time; settings that would change a started leg can't be edited.

2. **Card-detected banner.** Shown when an unassigned card is mounted. It shows:
   - the volume name, media type if known, and used of total capacity
   - which camera folders were found, and "looks like A-cam" when the signature matches
   - Buttons: **Ignore**, **Assign to…** (a menu of empty slots), and the primary button **Assign to A001 and Start** (or "Assign to A001" when `startOnAssign` is off).

3. **Board.** A dotted-grid background and three columns:
   - **Cards, grouped by camera.** Each group label reads like "A-cam · Canon R5C · CFexpress", with a "+ Card" link that adds a slot.
     - **Card chip** (about 280×64, rounded 10): name in bold, status text on the right ("Safe to format" in green with a checkmark, "Backup 1 · 64%", "Backups up next", or "1 file failed" with the failure symbol), and a line like "EOS_DIGITAL · 178 GB · from Working SSD". At the bottom, a **segmented leg bar** with one segment per destination, in order:
       - green when verified
       - blue when copying, filled to the job's `progressFraction`
       - orange while verifying (`isVerificationPhase`)
       - red when failed
       - grey when queued or not started
       - diagonal hatching when held
     - The chip border takes the card's overall status colour.
     - **Empty slot**: a dashed outline with "Insert a card". The suggested slot pulses (no pulse under Reduce Motion) and accepts a dropped card.
   - **Primary drive tile** (middle, taller).
   - **Backup drive tiles** (right, stacked).
   - **Each drive tile** shows:
     - a drive glyph, the name, and a role badge (PRIMARY, BACKUP 1…)
     - "kind · capacity · free"
     - a capacity bar: used space in grey, plus this project's share in light grey, hatched while it's still only planned
     - "472 GB this project · 880 GB free after"
     - a status line: "3 of 4 cards verified", "Copying A002 · 238 MB/s", "Waiting · 2 copies queued, 1 held", or "Ready · copies from Working SSD"
     - **Disconnected**: dashed yellow outline, `WarningSymbol`, and "Copies to this drive wait until you plug it in. Nothing else is held up."
     - Free space comes from `TransferEngine.systemAvailableCapacity(at:)` or URL resource values. Pre-flight: warn on the tile when the project's remaining bytes for that drive exceed its free space. The engine still does its own per-job check.
   - **Connectors**, drawn behind the nodes:
     - With `.primaryCopy`: each card → primary, then primary → each backup.
     - With `.card`: each card → every drive.
     - Get node frames with `anchorPreference` (keyed by node id) and draw cubic Béziers in a `Canvas` overlay. Each curve runs horizontally out of the source's trailing edge and into the target's leading edge. Spread the card lines' entry points down the primary tile's leading edge.
     - Line style by leg state: verified is a solid green line at about 80% opacity; the active leg is blue with moving dashes; verifying is orange; failed is a red short-dashed line; queued is a grey dashed line; held is grey dotted. Shared drive→drive lines take the state of whichever leg is using them now, or grey "2 queued".
     - On the active connector, show a small pill label such as "A002 · 64%".
   - **Data particles on the active connector**: `TimelineView(.animation)` plus `Canvas`, with 3–5 glowing dots moving along the curve.
     - Scale their speed by a log of `job.speedBytesPerSecond`, so faster copies look faster.
     - Blue while copying. Orange while verifying, flowing back from the drive, because the read-back re-reads the destination.
     - The destination tile glows softly while it's being written.
     - With Reduce Motion or the Motion setting off: no particles or pulsing. Draw the active line trimmed to `progressFraction` instead.
     - Only the running leg animates, so a long overnight run stays cheap. Make sure `TimelineView` pauses when nothing is running.
   - The board scrolls horizontally if the window is narrower than it.

4. **Run strip** (footer):
   - **NOW**: the current leg, e.g. "A002 → Archive 28TB · 114 GB of 178 GB · 238 MB/s · about 5 min left". Use `progressDone`, `progressTotal`, `speedBytesPerSecond` and `etaText`, which already exist.
   - On the right: "Project: copy 7 of 12 · 71% · about 25 min left".
   - A full-width project progress bar, weighted by bytes across all legs.
   - **UP NEXT**: chips for this project's queued jobs, in real queue order (`queue.jobs` filtered by `queue.isQueued(_:)`).
   - **HELD**: dashed red chips that say why, e.g. "D001 → 2 backups, until its failed file is fixed".
   - When empty: "Each card copies to Working SSD first, then to Archive 28TB and Projects HDD from that verified copy. Nothing is read from a card until you assign it."

### Card inspector (popover on a card chip)

- **Header**: card glyph, "A002 · A-cam, Canon R5C", and "EOS_DIGITAL · 178 GB · 1,214 files".
- **Status box**, one of three:
  - **Safe to format** (green): "All 3 copies verified. Each file's SHA-256 matches on the card, Working SSD, Archive 28TB and Projects HDD."
  - **Done reading** (neutral): "Done reading — you can eject it" and "Not safe to format yet: 2 of 3 copies still to verify. The backups read from Working SSD, not the card."
  - **Failed** (red): "1 file failed on Working SSD" and "Backups are held, so a bad copy never reaches the other drives. The other 311 files verified." Below it, a box listing the failed file's relative path (monospaced), its size and the engine's error message.
- **One row per leg**: a status symbol, the drive name, and detail on the right: "1,214 verified · 9m 40s", "Copying · 64%" with a bar and "114 of 178 GB · 238 MB/s · about 5 min left", "Queued · next in line", or "Held".
- **A hash-check line**, e.g. "Hash check: card and Working SSD match on 1,214 of 1,214 files."
- **Manifest line** when one was written.
- **Buttons**: **Show Jobs** (selects the leg's job and switches to Files), **Eject Card**, and for failures **Retry Failed Files** (primary) and **Back Up the N Verified Files**.

### New Project sheet

- **Project name** and **Shoot date**.
- **Cameras and cards**: rows of Label, Camera, Card prefix, and a Cards stepper, each with a remove button. **+ Add Camera**. Show a count such as "3 cameras · 4 cards".
- **Where each card is copied**:
  - PRIMARY, BACKUP 1 and BACKUP 2 rows, each with a drive pop-up (mounted volumes with free space; an unmounted saved drive shows `WarningSymbol` and "not connected") and a **Folder…** button. **+ Add Backup** allows up to 3.
  - **Backups copy from** radio:
    - **The verified primary copy**: "The card can come out as soon as its primary copy verifies, freeing the reader for the next card."
    - **The card, once for each drive**: "Every copy comes straight off the card. Slower, and the card stays in until every copy is done."
- **Folder layout on each drive**: token chips Project / Shoot date / Camera / Card, then "card contents, folders kept as the camera wrote them", with a live preview path in monospace.
- **Checksum** and **Verify** pop-ups. Default them to the user's saved `hashAlgorithm` and `verificationPolicy`. Picking "Never" shows a note that cards can never reach "Safe to format".
- Checkboxes: **Save a checksum manifest beside each card's copy** and **Start a card as soon as I assign it**.
- Footer: "4 cards × 3 copies = 12 verified copies", **Cancel**, and **Create Project** (default). Disable it until there's a name, at least one camera with at least one card, and a primary drive.

### Look

Use system materials and semantic colours (`.secondary`, window background, etc.) so it works in light and dark mode. The mockups are dark mode. Use corner radii of 10 for cards and 14 for drive tiles, and small uppercase role badges. Follow the HIG and the accessibility conventions already in the codebase:

- `accessibilityLabel` on icon-only buttons
- VoiceOver should read each card chip as one element, for example "A002, Backup 1 copying, 64 percent"
- keyboard focus should reach chips and buttons

## Order of work

Build and test after each phase, then commit with a clear message.

1. **Model, persistence and ProjectCoordinator, with no UI.** Add a headless test, `Scripts/ingest_test.swift` plus `Scripts/run_ingest_test.sh`, modelled on `run_queue_test.sh`. Use temporary folders as fake cards and drives. Prove that:
   - assigning a card creates a primary job with the right sources and destination, and the files land at `…/A001/DCIM/…`
   - backups are created only after the primary verifies, and they read from the primary
   - a failed primary holds its backups
   - the hash chain catches a backup whose bytes differ (corrupt one file in the primary between legs)
   - jobs run one at a time, in order
   - `persistsSettings = false` leaves the user's defaults alone
   - an interrupted leg is detected after a reload
2. **Settings ▸ General**, the `ContentView` switch, and an empty `VisualIngestView`.
3. **CardWatcher**, the banner, slot assignment and drag-and-drop.
4. **The board**: tiles, chips, connectors and particles.
5. **Inspector**, run strip, eject, manifests, retry and hold.
6. **README**: add a "Visual Ingest" feature bullet in the same style as the others.

Before you finish, run:

- `swift build`
- `swift run -c release vericopy-selftest`
- `./Scripts/run_queue_test.sh`
- `./Scripts/run_ingest_test.sh`
- `./Scripts/build_app.sh`

All must pass.

## Done means

- [ ] Classic mode is unchanged, and switching modes mid-run doesn't interrupt anything.
- [ ] A project with 3 cameras and 4 cards, a primary and 2 backups produces 12 ordinary jobs that appear in the classic list with readable names.
- [ ] No card is read until I assign it. No card is ever modified.
- [ ] Backups never start from a primary copy that had a failure, unless I explicitly release them.
- [ ] "Safe to format" appears only when every copy is verified and the hash chain matches.
- [ ] An unplugged backup drive delays only its own legs.
- [ ] Animation runs only for the active leg and turns off with Reduce Motion.
- [ ] Projects and their results survive a relaunch.
- [ ] All tests pass and the app builds with `build_app.sh`.
- [ ] Your final message explains the new files, how a card becomes jobs, and anything you were unsure about.
