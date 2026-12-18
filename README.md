# VeriCopy

A stable, native macOS replacement for TeraCopy: copy or move files with real,
read-back checksum verification.

To set it up, see [Installing](#installing). To get a newer version, see
[Updating](#updating).

## Features

- **Job queue.** The sidebar lists copy jobs; each job has its own files,
  destination, mode, and verification settings. Build several jobs, then
  **Start Queue** to run them one after another. The queue stays open while it
  runs: a job you set up mid-run (files plus a destination) joins the end of
  the line, and jobs not yet started can be dragged into a new order (or
  right-click ▸ Move Up/Down) without disturbing the job that is copying.
  The run controls (Start/Stop Queue, Pause, Cancel) sit in the window
  toolbar, and every command is also in the **Queue** and **Job** menus with
  keyboard shortcuts (⌘R start, ⌘. cancel, ⌘↩ run the selected job, ⌘1/⌘2
  file list or statistics).
  Pressing one job's **Copy Now** runs just that job, but anything you set up
  while it copies still queues behind it; jobs that were already waiting can
  join with **Add to Queue**. Finished jobs stay in the
  list with their complete per-file results — every file still shows its
  verified status and checksum. Jobs can also be run individually, re-run,
  or removed (right-click). **Rename any job** to label what it's copying —
  double-click its name in the sidebar, or right-click ▸ Rename. The label
  also appears in completion notifications.
- **Visual Ingest (optional).** For offloading camera cards, flip the
  **Visual Ingest** switch at the top of the sidebar (or View ▸ Visual Ingest,
  ⌃⌘2). Your usual cameras (A, B, C, drone…) are set once in Settings ▸
  Cameras. A **project** lists your cameras and their cards (A001, A002…), a
  primary drive and up to three backups, drawn as a board with animated lines
  showing where each card is going. Insert a card and VeriCopy offers it for
  the suggested slot; nothing is read from a card until you assign it. A card
  that doesn't show up in the readers list (one VeriCopy doesn't recognise,
  or files already copied off a card) can still be added: click the folder
  button on an empty slot, or right-click it and choose **Add Folder…**, and
  pick the card or folder. It is copied like any other card. Your
  destination drives are never offered as cards, and a card that was
  formatted or shot on again after its slot copied it counts as a new card
  for a new slot, never copied into the old card's folders. Each
  card copies to the primary first; once that copy verifies, the backups copy
  from it (or from the card, if you choose), and each backup's checksums are
  checked against the card's own; if a backup finds files the primary never
  read, the primary copies them from the card before the backup passes. A
  card is marked **Safe to format** only when every copy has verified — the label is all it does: VeriCopy never
  formats, erases or deletes anything. If a file fails on the primary, the
  backups are held so a bad copy never spreads; Retry Failed Files copies
  only those files. A backup that doesn't match the card is copied again from
  the card itself. Each card has its own folder on every drive: a Re-queue or
  retry replaces the earlier attempt there without asking, and a card is never
  copied into a folder that already holds files from somewhere else (Project
  Settings warns when two projects' cards would share folders). A project can
  also wait for Start Copying on each card instead of starting it on assign;
  those cards keep waiting while other cards copy. A newly inserted card copies
  to the primary before waiting backups run, so the reader isn't idle while they
  catch up (a Project Settings choice, on by default). A
  card's copy stopped by a quit or an unplugged drive has a Resume button; as it
  resumes, the card is checked again for anything the saved job doesn't know of.
  A project holds a whole shoot: **New Day** starts the next shooting day,
  card numbers carry on from the last day's, `{Date}` folders follow each
  card's own day, a `{Day}` folder (Day 01, Day 02…) is there to opt in to,
  and earlier days' cards fold into one line per camera once all are safe to
  format. Card folders can also be named after the reel name the camera gave
  the card (ARRI, RED, Blackmagic and Kinefinity) instead of its slot, and a
  card whose reel name belongs to a different camera than the slot suggested
  for it is flagged, never moved for you. With **Read the card a second time
  and compare** on, each card is read once more after its primary copy
  verifies, straight from the card rather than from memory, and every checksum
  is compared with the first read; a card isn't done reading or safe to format
  until they agree, a file that reads differently holds the backups that
  haven't copied it, and **Copy Again from the Card** settles it. Each card
  gets an **offload report** once it is safe to format (or finishes with
  failures): JSON, a self-contained HTML page and a matching PDF, with every
  copy's drive, folder, times, speed and hash check, any failures, and a clip
  table (duration, codec, resolution, frame rate, start timecode and a
  thumbnail, read from the primary copy). Reports go in a `_Reports` folder at
  the project level on every drive, never inside a card folder, and **File ▸
  Export Day Report…** or the board's Day Report button writes one for the
  whole day. Project Settings can also write an ASC MHL for each card's copy
  (XXH128, XXH3-64, xxHash64, MD5 or SHA-1), in place of the checksum
  manifest. Every copy is an ordinary job in the same queue, so Classic mode
  shows exactly the same work. Copies run one at a time, unless a project has
  **Copy to several drives at once** on: then a new card copies to the primary
  while earlier cards back up, up to three copies together (Settings ▸
  General), with each drive written by one copy at a time, each card read by
  one, and a spinning drive never read and written at once. Classic and API
  jobs always run alone, and a drive unplugged mid-run stops only the copies
  that use it. Classic stays the default, and switching modes changes only the
  window.
- **Copy / Move / Verify modes.** Verify mode compares an existing destination
  against the source without writing anything.
- **True verification.** Every file is hashed while it is copied, then the
  destination is re-read from disk with the file-system cache bypassed
  (`F_NOCACHE`) and hashed again. A match means the bytes on disk are right —
  not just the bytes in RAM.
- **Checksum algorithms:** SHA-256 (default), SHA-512, SHA-1, MD5, xxHash64,
  XXH3-64, XXH128, CRC-32. The xxHash family is the usual choice for camera-card
  offloads: several times faster than the others, written in the big-endian form
  `xxhsum` and ASC MHL use. XXH128 is the one to pick for new work, and the one
  other offload tools now default to.
- **Verification policy per task.** Choose when copied data is read back and
  checked: **Each file** (verify immediately after each file copies),
  **At end** (copy everything first at full speed, then run one verification
  pass — for moves, each source is deleted only after its copy verifies), or
  **Never**. The read-back pass costs a full re-read of everything written,
  roughly doubling total time on the same disk. Checksums are always computed
  in-flight, so the manifest export works under every policy. The choice is
  remembered between launches.
- **Pipelined I/O.** The next chunk is read from the source while the current
  chunk is hashed and written to the destination (double-buffered, 8 MiB
  chunks, zero per-chunk allocations, contiguous preallocation of the target
  file). Large transfers run at the destination drive's hardware limit.
- **Pause / Resume / Cancel** at any point, with per-file and overall progress,
  live speed, and ETA.
- **Auto-scroll** (checkbox in the footer, on by default): the file list
  follows the transfer, keeping the file currently being copied or verified
  centered and highlighted. Untick it to browse the list freely mid-run.
- **Stats view.** The toggle at the top-right of a job switches between the
  file list and a live dashboard: Copied / Verified / Failed / Waiting
  counters, total bytes read & written, and a read/write speed graph. During
  an end-of-job verification pass you can watch the write line drop to zero
  while the read line carries on — that's the read-back happening.
- **Crash-safe writes.** Data is written to a hidden `.vcpart` partial file and
  renamed into place only when complete, so the destination never holds a
  half-written file. Partials are cleaned up on cancel or error.
- **Resume after a quit, a restart or an unplugged drive.** A running job's
  progress is saved as each file finishes. If VeriCopy quits or the Mac restarts
  mid-job, the job comes back marked **interrupted** the next time you open the
  app. If a drive is unplugged mid-job, the job stops there as **interrupted**
  instead of failing every file left. Either way, **Resume** carries on without
  copying again the files that were already done — after checking that they
  still are. See [Resuming interrupted jobs](#resuming-interrupted-jobs).
- **Per-file error isolation.** One unreadable file is marked failed and the
  queue keeps going — the job never dies because of one bad file.
- **Conflict handling:** Skip / Keep Both / Overwrite, with "apply to all",
  showing size and modification date of both files.
- **Safe moves.** Same-volume moves are instant renames; cross-volume moves
  copy, verify, and only then delete the source. Empty source folders are
  cleaned up afterwards.
- **Metadata preserved:** dates, permissions, extended attributes, ACLs, and
  Finder tags travel with the files (via `copyfile`); symlinks are copied as
  symlinks.
- **Completion notifications.** A macOS banner + sound when a job (or the whole
  queue) finishes — configurable in Settings (⌘,) to fire after each job or only
  when the queue is done, and optionally only on failure. Can also **text you via
  iMessage**: enter a phone number or Apple ID and VeriCopy sends a short summary
  through your Messages app (no passwords stored; macOS asks once for permission
  to control Messages). Notifications are best-effort and fully isolated — a
  failed or denied notification never affects a copy.
- **Receive photos straight from your camera (built-in FTP server).** macOS no longer
  ships an FTP server, so VeriCopy has one. Click **FTP Server** at the right-hand end
  of the main window's toolbar (or choose Window ▸ FTP Server) to open its window. Pick
  a folder, set a username/password, and press **Start Receiving** — the window then
  shows the exact address, port and username to type into the camera. Every arriving photo is
  **checksum-verified**: VeriCopy hashes the incoming data, then re-reads the saved file
  from disk (cache bypassed) to confirm it matches. Files stream into a hidden `.vcpart`
  and are only renamed into place when complete, so a dropped WiFi connection never
  leaves a half-written frame. Both **passive and active** FTP modes work (cameras
  differ — if yours won't send, flip that setting first). Name collisions are saved
  alongside rather than overwriting, deletes are refused, connections are restricted to
  your local network, and the password lives in the Keychain. The server **never starts
  on its own** — only when you press Start — and it keeps running if you close its
  window: the toolbar button's antenna takes the accent color and the menu-bar icon
  changes while it's listening. The window's **Activity** list shows each connection,
  login and transfer, which helps when a camera won't connect. **Create job from received files** hands an ingest straight to the normal
  verified-copy pipeline for a backup in the same pass.
- **Keeps the Mac awake, then sleeps when done.** While a queue is running,
  VeriCopy holds a power assertion so the Mac won't idle-sleep mid-transfer —
  the *display* is still free to turn off, so an overnight copy doesn't burn
  the screen. Verify it any time with
  `pmset -g assertions | grep -i vericopy`; it disappears the moment the
  queue ends. The queue has one **When Done** choice (Do Nothing / Sleep the
  Mac / Quit VeriCopy), set from the toolbar, Queue ▸ When Queue Finishes or
  Settings ▸ Energy; the toolbar label shows what is armed. A run made up only
  of jobs from the local API never sleeps or quits. Before it acts
  you get a floating, cancelable countdown (30 s by default) that appears over
  other apps and wakes the display first. It is **skipped entirely** if the run
  had failures or you stopped the queue — on a failed run VeriCopy tells you it
  didn't sleep rather than hiding the problem behind a dark screen.
- **Menu bar indicator.** VeriCopy adds a small icon to the menu bar — a
  progress ring while a job runs, a plain icon (with a warning glyph if the
  last run had failures) when idle. Click it for a compact panel: live
  progress and speed for the running job with quick Pause/Cancel, or a
  summary of the last finished job, plus Start Queue and Open/Quit shortcuts —
  all without bringing the main window forward.
- **Local API for other apps on this Mac.** VeriCopy answers HTTP on
  `http://127.0.0.1:8787` so another program — a dashboard, a script — can start verified
  copies and moves and poll their status: `POST /api/jobs`, `GET /api/jobs/:id`,
  `GET /api/jobs`, `POST /api/jobs/:id/cancel`, `GET /api/health`. API jobs join the same
  queue as the ones you build in the window and show up there. `GET /api/history` reads the
  history log: every job that ended, from the API or the window, kept in
  `~/Library/Application Support/VeriCopy/history.jsonl` after quitting and after Clear
  Finished, with each folder's file count and size so a dashboard can check the copy later. A request copies by default;
  `"mode": "move"` moves, which across drives copies, verifies and only then deletes each
  source — a file is never removed on the strength of an unverified write. An optional
  `"algorithm"` (`"sha256"`, `"xxh128"`, `"md5"`…) picks the checksum for that job; without it
  the job uses the one selected in the window. The API **never
  overwrites**: it refuses outright if the destination folder already exists. Source and
  destination must both sit inside an allowlist you keep in
  `~/Library/Application Support/VeriCopy/api-config.json`, where `"allowMove": false`
  makes it copy-only. The listener is bound to the loopback address, so nothing on your
  network can reach it, and requests from browsers are rejected. Turn it off in
  Settings ▸ API. Full reference in [API.md](API.md).
- **Pre-flight free-space check** before a single byte is written.
- **Checksum manifest export** (`.sha256`/`.md5`/`.xxh64`/`.xxh128`/… in `shasum` format,
  `.sfv` for CRC-32) after a run. One hash per file: because a verified copy has an
  identical source and destination hash, the single recorded value represents
  both. Files that **failed** verification are omitted (their destination
  doesn't match the recorded hash), and the app tells you how many were left
  out. Files copied with verification off are included but flagged, since only
  the source was hashed. The output is checkable with the standard
  `shasum -c` / `md5sum -c` / `xxhsum -c` tools.
- **ASC MHL** (the film and TV industry's media hash list, v2.0). Tick **Write ASC
  MHL** next to a job's destination and when the job finishes VeriCopy adds the next
  generation to an `ascmhl` folder inside each copied folder: a manifest of every file and its hash, plus the chain file that lets a later
  check notice a manifest changed after the fact. A card that arrives with a history
  from an earlier offload keeps it: the copied files are checked against the hashes
  that history first recorded, a mismatch is recorded as failed and reported, and a
  history that no longer matches its own chain is refused rather than extended.
  Nested histories are referenced, and nothing is written to the source. ASC MHL
  records XXH128, XXH3-64, xxHash64, MD5 or SHA-1, so ticking it on a job set to
  SHA-256, SHA-512 or CRC-32 switches the job to xxHash64. Hashes come
  from the copy itself, so it costs no extra read. Not for top-level loose files
  (there is no folder to hold the history), and not for API jobs. The output checks
  with the reference `ascmhl verify` tool. A finished job can also write one from
  **File ▸ Write ASC MHL**.
- The app blocks idle sleep during a transfer and warns before quitting
  mid-transfer; a job stopped by quitting can be resumed at the next launch.

## Resuming interrupted jobs

VeriCopy saves each running job in `~/Library/Application Support/VeriCopy/Jobs`:
its settings, its source and destination, every file in its plan, and how far each
file got (with its checksum, once it has one). Progress is recorded when a file
reaches a durable point — writing began, the copy landed with its checksum, or a
final verdict — never on progress ticks.

**After a quit, crash or restart**, the next launch lists the job at the top of the
queue, marked **interrupted**. Nothing starts on its own.

**If a drive is unplugged mid-job** — the destination, or a drive a source is on — the
job stops at the file it was on and is marked **interrupted**, saying which folder went.
Without this, every remaining file would fail one by one and the job would end "with
errors". When a file fails, VeriCopy checks whether the destination folder, or the folder
the source was picked from, is still there. If it has gone, the drive is the cause, not
the file. After a device error, VeriCopy waits up to two seconds for macOS to finish
unmounting before it decides. The file it was on is left waiting, not failed, and its saved
state stays at the last point it reached. The queue stops too, since the jobs behind it may
need the same drive. Jobs still waiting are not started, the When Done action does not run,
and a notification says the job stopped. Reconnect the drive and press Resume. A file
that goes missing while its folder is still there is still a per-file failure, as before. The job shows what a resume
will do (how many files will be rechecked, verified, retried or copied), and each file
says what will happen to it. Press **Resume** (toolbar, the job's banner, right-click,
or Job ▸ Resume Interrupted Job), or **Remove** the job to forget it — files already
at the destination stay where they are.

**Before anything is touched**, Resume checks that the destination is there, writable
and the same drive as before (by volume UUID, not by path), and that every source with
work left is mounted and the same drive. If not, the job stays interrupted with a
reason, such as "connect the drive, then press Resume again". The same check runs again
when the queue reaches the job.

**Then the resume settles what the interrupted run left behind**, before copying
anything new:

- Any leftover `.vcpart` partial is deleted. A partial is never taken for a finished file,
  however much of it was written.
- A file recorded as finished is **read back from the destination and compared with its
  saved checksum**. It is kept only if it still matches. If it is missing or has changed,
  it is copied again; if its source is gone too, it is marked failed.
- A file that had landed but not yet been verified is verified now.
- A file that was mid-copy is compared with its source. If its copy turns out complete it
  is kept; otherwise it is copied again.
- Failed files are retried. Files never started run as new, under the job's usual
  conflict policy.

The resume keeps the job's mode, checksum algorithm, verification policy, metadata
setting and Write ASC MHL choice. An ASC MHL generation is written when the resumed job
finishes, as it would have been for the uninterrupted job, and it records the files
rechecked on resume along with the ones copied. Moves stay safe: a source is deleted only when its destination copy *and* the
source as it is now both hash to the saved checksum. A source that changed after it was
copied is copied again rather than deleted. Same-volume moves behave as before.

Saved jobs are versioned. A record VeriCopy cannot read — written by a newer version,
damaged, or with paths that leave the destination — is reported at launch and left
exactly as it is, never overwritten or deleted.

**Limitations**

- **Rechecking costs a read.** Every file a resume keeps is read back in full first, so
  resuming a large job that was mostly done spends time re-reading what was copied.
- **A same-volume move has no checksum.** It is a rename, so a resume can only confirm the
  file is still at the destination.
- **The last moments can be lost.** Progress is synced to disk every few seconds. After a
  power cut, a file finished in that window may be recorded as not started. Its copy is
  then still at the destination, so the resume asks about it like any existing file under
  the conflict policy. A move whose source was deleted in that window is kept as moved, but
  marked unverified, because there is no checksum left to prove it.
- **"Apply to all" conflict answers are not saved.** A resume asks again about files it
  has not settled.
- **Cancelling ends a job.** Only a quit, crash, restart or unplugged drive leaves a job
  resumable. A job cancelled with Cancel or Stop Queue finishes as cancelled and is not saved.
- **An unplugged drive is recognised by its folder vanishing.** A network share that stays
  mounted but stops answering is not: its files fail one by one, as before, and are retried
  only by running the job again. A folder deleted or renamed mid-job looks the same as an
  unplugged drive, so the job stops and waits for it.
- **Only running jobs are saved.** Jobs that were waiting in the queue, not yet started,
  are not kept across a quit.

## Installing

VeriCopy is built from source on your own Mac. You need:

- macOS 14 Sonoma or later.
- The Xcode Command Line Tools (Swift 6 or later). The full Xcode app is not
  needed. To install the tools, run `xcode-select --install`.

Clone the repository and build:

```bash
git clone https://github.com/sbrignac29/TeraCopy-Replacement.git
cd TeraCopy-Replacement
./Scripts/build_app.sh
```

The script runs the engine self-tests, builds a release binary, and writes
`VeriCopy <version> (<build>).app` into the repository folder. The build number
is the commit count, so a higher number is newer. The last line it prints is
the bundle's full path.

You can double-click that bundle where it is, but it's better to install it in
`/Applications` under a fixed name. Then updates replace it in place, and the
Dock and Spotlight always open the current version. Use the bundle name the
script printed:

```bash
ditto "VeriCopy 1.0 (33).app" /Applications/VeriCopy.app
```

VeriCopy asks for permissions only when a feature needs them: notifications,
control of Messages (for iMessage alerts), the local network (for the FTP
server), and Keychain access (for the FTP password).

**The prebuilt `VeriCopy.app` in the repository** runs without the build tools.
However, it runs only on Apple silicon, and it's an older build than the source.
Check the title bar for its build number. If you downloaded it as a ZIP instead
of cloning, macOS blocks the first launch because the app isn't notarized. To
open it, go to System Settings ▸ Privacy & Security and click **Open Anyway**.

**If the build stops with "no usable macOS SDK":** the macOS 27 SDK compiles
SwiftUI with a compiler plugin that ships only with Xcode. When that plugin is
missing, the script builds against an installed macOS 26 SDK instead, and it
stops only if neither is available. To fix this, install Xcode or a macOS 26
SDK, or point `SDKROOT` at an SDK that works:

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ./Scripts/build_app.sh
```

### Optional: a signing certificate that survives updates

Without a certificate, the script signs the app ad hoc. An ad-hoc signature is
tied to the exact binary, so the Keychain treats every new build as a different
app. After each update, macOS asks again for access to the saved FTP password.
It may also ask again for permission to control Messages. A self-signed
certificate gives every build the same identity, so **Always Allow** sticks.
You set it up once:

1. Open Keychain Access. Spotlight finds it. On macOS 15 and later it's in
   `/System/Library/CoreServices/Applications`, not in Utilities.
2. Choose **Keychain Access ▸ Certificate Assistant ▸ Create a Certificate…**
3. Name it `VeriCopy Local Signing`, set Identity Type to **Self-Signed Root**
   and Certificate Type to **Code Signing**, then click **Create**.
4. Run `./Scripts/build_app.sh` again. It prints
   `==> Signing with "VeriCopy Local Signing"`. If macOS asks whether
   `codesign` may use the key, choose **Always Allow**.

To use a certificate with a different name, set `VERICOPY_SIGN_IDENTITY` to that
name. Because the first build signed this way is a new identity, the Keychain
asks one more time. After that, it stops asking.

## Updating

VeriCopy doesn't update itself. To get a newer version:

1. Let any running queue finish. Export any checksum manifests you still need,
   because the job list isn't saved, so quitting clears it. Then quit VeriCopy
   (⌘Q). The build script won't run while any copy of VeriCopy is open, so it
   can't replace an app that's in the middle of a transfer.
2. In your clone, pull and rebuild:

   ```bash
   git pull
   ./Scripts/build_app.sh
   ```

3. Replace the installed copy, using the new bundle name the script printed:

   ```bash
   rm -rf /Applications/VeriCopy.app
   ditto "VeriCopy 1.0 (40).app" /Applications/VeriCopy.app
   ```

4. Open VeriCopy and check the title bar. It shows the version, build and
   commit, for example `VeriCopy 1.0 · build 40 (1a2b3c4)`. The build number
   should match `git rev-list --count HEAD`. A `-modified` suffix on the commit
   means the app was built from uncommitted changes to its source.

Your setup is stored outside the app bundle, so replacing the bundle keeps all
of it:

- Settings and remembered choices, such as notifications, When Done, and
  verification policy. They're tied to the bundle ID `com.spencerbrignac.vericopy`,
  not to the file.
- The API allowlist in `~/Library/Application Support/VeriCopy/api-config.json`.
- The FTP password in the Keychain. Without the signing certificate above,
  macOS asks again for access to it, or VeriCopy asks you to type it again in
  the FTP Server window.

Every build leaves a new `VeriCopy <version> (<build>).app` in the repository
folder. Git ignores them, so move the old ones to the Trash once the new one
works. Run only one copy at a time, because all copies share the same settings.

## Usage

1. Drag files/folders into the window (or **Add…** / ⌘O).
2. Pick a destination with **Choose…**.
3. Pick mode (Copy / Move / Verify) and checksum algorithm.
4. Hit **Copy**. Watch per-file status: Copying → Verifying → “SHA-256 verified”.

## Testing

The copy engine is UI-independent (`Sources/VeriCopyCore`) and has a headless
test suite covering copy integrity, corruption detection, conflict policies,
same/cross-volume moves, pause/cancel cleanup, free-space pre-flight, xxHash64,
XXH3-64 and XXH128 known answers, ASC MHL histories across a card → shuttle → RAID offload, and
resuming interrupted jobs (saved records, rechecks, partial cleanup, safe moves and
unplugged drives):

```bash
swift run -c release vericopy-selftest                          # full check suite
swift run -c release vericopy-selftest --stress                 # + 1,501-file / 256 MB stress run
swift run -c release vericopy-selftest --external "/Volumes/X"  # round-trip test on a real drive
swift run -c release vericopy-selftest --bench ["/Volumes/X"]   # throughput benchmark
./Scripts/run_queue_test.sh                                     # queue sequencing test (app layer)
./Scripts/run_ingest_test.sh                                    # Visual Ingest: legs, hash chain, hold, retry, reload
```
