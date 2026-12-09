# VeriCopy

A stable, native macOS replacement for TeraCopy: copy or move files with real,
read-back checksum verification.

**The app:** `Scripts/build_app.sh` writes `VeriCopy <version> (<build>).app` to
this folder — double-click to run, or drag it to `/Applications`. The build number
counts commits, so the highest is the newest, and the title bar shows the version
and commit of the copy you're running. `VeriCopy.app` is the last bundle committed
to git. Run one copy at a time: they share settings.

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
- **Copy / Move / Verify modes.** Verify mode compares an existing destination
  against the source without writing anything.
- **True verification.** Every file is hashed while it is copied, then the
  destination is re-read from disk with the file-system cache bypassed
  (`F_NOCACHE`) and hashed again. A match means the bytes on disk are right —
  not just the bytes in RAM.
- **Checksum algorithms:** SHA-256 (default), SHA-512, SHA-1, MD5, CRC-32.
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
  ships an FTP server, so VeriCopy has one. In **Settings ▸ Receive**, pick a folder,
  set a username/password, and press **Start Receiving** — the panel then shows the
  exact address, port and username to type into the camera. Every arriving photo is
  **checksum-verified**: VeriCopy hashes the incoming data, then re-reads the saved file
  from disk (cache bypassed) to confirm it matches. Files stream into a hidden `.vcpart`
  and are only renamed into place when complete, so a dropped WiFi connection never
  leaves a half-written frame. Both **passive and active** FTP modes work (cameras
  differ — if yours won't send, flip that setting first). Name collisions are saved
  alongside rather than overwriting, deletes are refused, connections are restricted to
  your local network, and the password lives in the Keychain. The server **never starts
  on its own** — only when you press Start — and the menu-bar icon changes while it's
  listening. **Create job from received files** hands an ingest straight to the normal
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
  queue as the ones you build in the window and show up there. A request copies by default;
  `"mode": "move"` moves, which across drives copies, verifies and only then deletes each
  source — a file is never removed on the strength of an unverified write. The API **never
  overwrites**: it refuses outright if the destination folder already exists. Source and
  destination must both sit inside an allowlist you keep in
  `~/Library/Application Support/VeriCopy/api-config.json`, where `"allowMove": false`
  makes it copy-only. The listener is bound to the loopback address, so nothing on your
  network can reach it, and requests from browsers are rejected. Turn it off in
  Settings ▸ API. Full reference in [API.md](API.md).
- **Pre-flight free-space check** before a single byte is written.
- **Checksum manifest export** (`.sha256`/`.md5`/… in `shasum` format, `.sfv`
  for CRC-32) after a run. One hash per file: because a verified copy has an
  identical source and destination hash, the single recorded value represents
  both. Files that **failed** verification are omitted (their destination
  doesn't match the recorded hash), and the app tells you how many were left
  out. Files copied with verification off are included but flagged, since only
  the source was hashed. The output is checkable with the standard
  `shasum -c` / `md5sum -c` tools.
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

The resume keeps the job's mode, checksum algorithm, verification policy and metadata
setting. Moves stay safe: a source is deleted only when its destination copy *and* the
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

## Usage

1. Drag files/folders into the window (or **Add…** / ⌘O).
2. Pick a destination with **Choose…**.
3. Pick mode (Copy / Move / Verify) and checksum algorithm.
4. Hit **Copy**. Watch per-file status: Copying → Verifying → “SHA-256 verified”.

## Building from source

Requires only Xcode Command Line Tools (Swift 6+):

```bash
./Scripts/build_app.sh    # runs the test suite, builds, bundles, signs VeriCopy <version> (<build>).app
```

## Testing

The copy engine is UI-independent (`Sources/VeriCopyCore`) and has a headless
test suite covering copy integrity, corruption detection, conflict policies,
same/cross-volume moves, pause/cancel cleanup, free-space pre-flight, and resuming
interrupted jobs (saved records, rechecks, partial cleanup and safe moves):

```bash
swift run -c release vericopy-selftest                          # full check suite
swift run -c release vericopy-selftest --stress                 # + 1,501-file / 256 MB stress run
swift run -c release vericopy-selftest --external "/Volumes/X"  # round-trip test on a real drive
swift run -c release vericopy-selftest --bench ["/Volumes/X"]   # throughput benchmark
./Scripts/run_queue_test.sh                                     # queue sequencing test (app layer)
```
