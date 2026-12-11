# Claude Code prompt: close Visual Ingest's gaps with real DIT offload tools

Paste everything below the line into Claude Code, run from the root of the VeriCopy repo. Or tell Claude Code: *"Read DIT_PARITY_PROMPT.md and do what it says."*

---

## The task

Visual Ingest (see `VISUAL_INGEST_PROMPT.md` and the README's Visual Ingest bullet) is already as safe as the offload tools DITs use on set: OffShoot (formerly Hedge), Pomfort Silverstack and ShotPut Pro. Its gaps are in throughput and paperwork. Close six of them, one phase each:

| Phase | Gap | In short |
|---|---|---|
| 1 | Queue order | A new card's primary copy waits behind every earlier card's backups, so the reader sits idle. |
| 2 | Checksums | ASC MHL can't write xxh128 or xxh3, the formats the industry now defaults to. |
| 3 | Reel names | Folders are named after slots (A001), not the reel name the camera gave the card (A001R2AB). |
| 4 | Shooting days | A project has one shoot date, so a multi-day shoot needs a project per day. |
| 5 | Card re-read | The card is read once. Nothing catches a misread from it when backups copy from the primary. |
| 6 | Offload reports | There is no human-readable report (PDF or HTML) per card or per day. |
| 7 | Concurrent copies | Every copy runs one at a time, so a card and two backups take about twice as long as writing them all at once. |

The phases are ordered from least to most risky, not by value. Phase 7 is the biggest win but changes the queue itself, so it goes last: the phases before it then don't have to be rebuilt on top of a new queue.

I'm still learning Swift. Work in small steps. At the end of each phase, explain what you built and why in plain language, including any SwiftUI, Combine or concurrency pattern I might not know.

## Before writing code

1. Branch off `visual-ingest` into a new branch called `dit-parity`. Don't commit to `main` or `visual-ingest`.
2. Read these files fully:
   - `README.md` (what the app promises), `VISUAL_INGEST_PROMPT.md` (the rules Visual Ingest was built under; they all still hold unless a phase below lifts one by name)
   - `Sources/VeriCopy/Ingest/`: all of it, above all `ProjectCoordinator.swift`, `IngestModel.swift`, `ProjectSheet.swift`, `CardInspector.swift`, `RunStrip.swift`, `BoardConnectors.swift`, `DriveTile.swift`, `CardChip.swift`
   - `Sources/VeriCopy/QueueViewModel.swift`, `TransferJob.swift`, `JobPersistence.swift`
   - `Sources/VeriCopyCore/Hashing.swift`, `ASCMHL.swift`, `ChecksumManifest.swift`, `Models.swift`, `ResumePlanning.swift`, `JobRecord.swift`, `JobStore.swift`
   - `Scripts/ingest_test.swift`, `ingest_resume_test.swift`, `ingest_brand_test.swift`, `run_ingest_test.sh`, `queue_test.swift`, and `Sources/vericopy-selftest/` (above all `ASCMHLChecks.swift`)
3. Before coding, give me a short plan for **Phase 1 only**: new files and every change to an existing file. Plan each later phase when you reach it. If anything in this prompt contradicts the code, say so and suggest a fix.

## Hard rules (all phases)

- Everything in `VISUAL_INGEST_PROMPT.md`'s hard rules still holds, unless a phase lifts one by name. In particular:
  - **Never read a card before I assign it.** Before assignment, VeriCopy may list a card's top-level names and read its capacity. Nothing more.
  - **Never write to, format, erase or delete anything on a card.** Never delete anything on a drive except VeriCopy's own `.vcpart` partials.
  - **Don't change how existing jobs copy, verify or hash.** Only Phase 2 may add to `Hashing.swift`, and only by adding new algorithms. Phase 7 may change `QueueViewModel` as described there. If you think you need to change `TransferEngine.swift`, stop and ask.
- Classic mode must behave exactly as before whenever no Visual Ingest project is involved. API jobs must behave exactly as before.
- **Saved data stays readable.** `projects.json` and saved job records from before this work must load unchanged. Add new fields as optionals with defaults, as `claimedFolder` and `removedCard` already do. Never change the folder path of a card that already has a leg started.
- No new package dependencies. macOS 14 minimum. Use only system frameworks.
- Use the existing `StatusColor`, `failureSymbolName` and `WarningSymbol`. Never show status by colour alone. Respect Reduce Motion. Every new control gets an accessibility label.
- A report, a re-read or any other extra never decides whether a copy succeeded unless this prompt says it does. If one fails, say so on the card, and leave the copy's own status alone.

## Phase 1: copy cards first

**The problem.** `ProjectCoordinator.enqueue` adds each job at the end of `queue.jobs`, and `nextQueuedJob` takes jobs in list order. So when card 2 is assigned while card 1's backups are waiting, card 2's primary copy runs only after all of them. Meanwhile the reader sits idle and card 2 can't come out. Silverstack's cascading copy and OffShoot both free the card as early as they can.

**Build:**

- A card leg is any leg that reads a card: every primary leg, plus every backup leg when `backupSource == .card`. A drive leg reads a drive (a backup leg with `.primaryCopy`, or a one-file retry job that copies from the primary).
- When a card leg's job is created, place it in `queue.jobs` just ahead of the first **waiting** drive-leg job from any project. Add a small, documented method to `QueueViewModel` for this, built on the same rules as `moveQueuedJobs`: never above `queueFloor`, never above a started job.
- Card legs keep their order among themselves (first assigned, first copied). So do drive legs.
- Never move a job that isn't Visual Ingest's: Classic and API jobs keep their places, and a card leg never jumps ahead of one.
- Place a job only once, when it's created. Never re-sort the queue afterwards, so a job I drag in Classic mode stays where I put it.
- **Project Settings:** a checkbox "Copy cards before backups" (default on), with the footer: "A newly inserted card is copied to the primary before waiting backups run, so the reader is never idle while backups catch up."
- **Run strip:** UP NEXT already shows real queue order, so it needs no change. Check that it shows the new order.
- **README:** one sentence in the Visual Ingest bullet.

**Tests** (add to `Scripts/ingest_test.swift`):
- Card 1's primary verifies and its two backups queue. Card 2 is then assigned. Card 2's primary runs before card 1's backups.
- With the setting off, the order is first-in, first-out, as today.
- A Classic job queued between them keeps its place, and no ingest job passes it.
- A job I moved by hand is not moved back.

## Phase 2: xxh3 and xxh128

**The problem.** `HashAlgorithm` has `xxh64`, but no XXH3-64 or XXH128. ASC MHL histories from OffShoot and Silverstack often record `xxh128`. `ASCMHL.makeHasher(for:)` can't compute it, so VeriCopy can't check those files against the history a card carries, and it can't write those formats either.

**This phase lifts the hashing rule in one way only: you may add new hashers.** Don't change the existing ones or how they're called.

**Build:**

- Add `HashAlgorithm.xxh3` ("XXH3-64") and `HashAlgorithm.xxh128` ("XXH128"). Implement them in pure Swift as streaming hashers, in the same shape as the existing xxHash64 one. Use the default secret and seed 0, as `xxhsum -H3` and `xxhsum -H2` do.
- Output in the canonical big-endian hex that `xxhsum` prints and ASC MHL records: 16 hex digits for XXH3, 32 for XXH128.
- The checksum manifest extensions are `.xxh3` and `.xxh128`, in a format `xxhsum -c` accepts. Check what `ChecksumManifest` writes for `xxh64` and match it.
- In `ASCMHL.makeHasher(for:)`, add `xxh3` and `xxh128`, so existing histories in those formats are checked.
- Let ASC MHL generations record `xxh3` and `xxh128`. Update the rule that ticking Write ASC MHL switches SHA-256, SHA-512 and CRC-32 jobs to xxHash64 (keep xxHash64 as the format it switches to), and update its README wording.
- In the project sheet's Checksum pop-up, list XXH128 first with the note "recommended for camera cards". Keep the default as my saved `hashAlgorithm`, as today. Don't change anyone's saved default.
- Performance: XXH3 should be at least as fast as xxHash64. Measure both on a 1 GB file of random bytes and tell me the numbers. If yours is much slower than xxHash64, say so. Don't hide it.

**Tests** (in `vericopy-selftest`):
- Known answers: take the official test vectors from the xxHash repository (`cli/xsum_sanity_check.c` at github.com/Cyan4973/xxHash) and cover every length class the algorithm branches on: 0, 1–3, 4–8, 9–16, 17–128, 129–240 bytes, and above 240 bytes across more than one stripe and more than one block. Put the vectors in the test file with a comment naming where they came from.
- Streaming: the same bytes hashed in one update and in uneven chunks (1, 7, 63, 4096 and 8 MiB) give the same result.
- If `xxhsum` is installed, check a few files against `xxhsum -H2` and `-H3`. Skip that check, saying why, when it isn't.
- ASC MHL: a history written by VeriCopy in xxh128 passes `ascmhl verify` if that tool is installed. A card whose history records xxh128 is checked against it, and a changed file is caught.

## Phase 3: reel names

**The problem.** DITs and editors name a card by its reel name, the name the camera gave it: ARRI `A001R2AB`, RED `A001_…RDM`, Blackmagic `A001_08151230_C001.braw`. Editors conform from those names. VeriCopy names the folder after the slot (A001), and never notices when a card is put in the wrong camera's slot.

**Build:**

- A pure function `CardDetection.reelName(topLevelNames:volumeName:) -> String?` that works out the reel name from what detection may already read (top-level names and the volume name), for ARRI, RED, Blackmagic and Kinefinity, using the patterns in `CardDetection.reelPatterns` and `footagePattern`. It returns nil when unsure. A wrong reel name is worse than none.
- Record it in `CardIdentity` as an optional `reelName`.
- A new `FolderToken.reel`. When a card has no reel name, `{Reel}` uses the slot label, so a path is never empty. The template preview in the project sheet shows both cases. The default template stays `{Project}/{Date}/{Camera}/{Card}`, so existing projects keep their paths.
- **The card chip and inspector** show the reel name under the slot label when there is one.
- **A wrong-camera warning in the card banner:** when the reel name's camera letter (the first character for ARRI, RED and Blackmagic) doesn't match the suggested slot camera's card prefix, show `WarningSymbol` and "This card's reel is B004R1XY, but A001 is an A-cam slot." Offer the matching camera's next empty slot first. Never assign on my behalf.
- Reel names are read only from names detection already lists. Don't read deeper into a card to find one.

**Tests:**
- The reel-name function: real-world name samples for each brand, plus near misses that must give nil (a `DCIM` card, a folder called `A001_backup`).
- A project whose template uses `{Reel}` lands the files in `…/A001R2AB/…`. A card with no reel name lands under the slot label.
- The banner warning appears for a mismatched prefix and not for a matching one (test the logic, not the view).
- An old `projects.json` without `reelName` loads and keeps its paths.

## Phase 4: shooting days

**The problem.** `IngestProject.shootDate` is one date. A real shoot lasts many days, and DITs keep them in one project with a folder per day.

**Build:**

- An `IngestProject.days: [ShootingDay]` list, where `ShootingDay` is `id`, `date` and `label` ("Day 01", editable). Add a `currentDayID`. An old project loads as one day made from its `shootDate`, and `shootDate` stays in the file so an older build can still read it.
- **Each slot records the day it was assigned on** (an optional `dayID` on `CardSlot`). The day is fixed once a leg has started. Before that, I can change it from the card inspector.
- `{Date}` uses the slot's day. A new `{Day}` token gives the day's label. The default template doesn't change.
- Card numbering continues across days, as on a real shoot: day 2's first A-cam card is A005 if day 1 used A001–A004. Slots don't reset per day.
- **Board header:** a day picker. "New Day" adds the next day (tomorrow's date, the next label) and makes it current. New assignments go to the current day. Show "Day 02 · Dec 7, 2026" in the header subtitle.
- **Board:** cards from earlier days collapse into one line per camera ("Day 01 · 4 cards · all safe to format"), which can be expanded. Cards from earlier days that aren't safe to format yet stay expanded. Never hide a failure.
- **Sidebar subtitle:** counts cover the whole project, as now.

**Tests:**
- An old project loads as one day and keeps every path.
- Cards assigned on day 1 and day 2 land under their own dates with `{Date}`, and under "Day 01" and "Day 02" with `{Day}`.
- A slot's day can't change once a leg has started.
- Slot labels continue across days.

## Phase 5: re-read the card

**The problem.** Each file is hashed once, as it's read off the card. With `.primaryCopy`, the backups are checked against that first read. If the card returned bad bytes on that one read, every copy carries the same bad bytes and still passes. DIT tools offer source verification for this: they read the card a second time and compare.

**Build:**

- A project option, "Read the card a second time and compare", off by default. Its footer: "Catches a card or reader that returned bad data. The card stays in longer: about one more full read."
- When the primary leg verifies, start one more job for the card: an ordinary queue job that reads the card's files and gives their checksums, so they can be compared with the primary leg's map (`checksums(forLeg:)`). First find out what Verify mode (`TransferMode.verify`) actually does: whether it reads both sides, and whether a finished job's items carry the source's checksum. Then tell me which you'll use and what it costs, before writing it.
  - If Verify mode also re-reads the whole primary copy, say so. That roughly doubles the cost. Propose the cheapest approach that doesn't change `TransferEngine`, and wait for my answer.
  - It must write nothing anywhere, above all on the card.
- Model it as part of the slot, not as a leg to a drive: a `cardCheck` on `CardSlot` with the same states as a leg. It doesn't appear as a segment on the leg bar. It shows as a row in the inspector ("Card re-read: 1,214 of 1,214 match") and as a small badge on the chip.
- With the option on, **"Done reading" waits for the re-read**, and so does **"Safe to format"**. Backups don't wait for it: they read the primary, not the card.
- **A mismatch** means the card and the first read disagree. Mark that file failed on the slot ("Read differently the second time"). Hold any backup that hasn't copied that file yet. Offer **Copy Again from the Card** for those files only. That copies them to the primary and re-reads them again. If they keep disagreeing, the card or reader is bad: say exactly that.
- The re-read is a card leg for Phase 1's ordering, and for Phase 7.

**Tests:**
- The option off changes nothing.
- The option on: a matching card reaches "Safe to format". Use a fake card folder and corrupt a file in it *between* the primary copy and the re-read: the mismatch is caught, the card isn't safe to format, and backups of that file are held.
- Nothing on the fake card changes. Compare its listing and modification dates before and after.

## Phase 6: offload reports

**The problem.** Productions expect an offload report per card and per day that someone can read: what was copied, where, when, how much, whether it verified, and what the clips are. VeriCopy writes only machine-readable manifests and MHLs.

**Build:**

- **The data first:** an `OffloadReport` Codable model built only from what VeriCopy already records: project, day, camera, slot, reel name, the card's volume name and capacity, file and byte counts, and for each leg the drive, folder path, start and end, duration, average speed, verified count, hash check, MHL and manifest paths, failures, and the card re-read result if Phase 5 ran. Write it as JSON next to the HTML, for scripts and asset managers (OffShoot Pro does the same).
- **HTML:** one self-contained file (inline CSS, images as data URIs) that prints cleanly in light colours, whatever the app's appearance. Sections: a summary header with one status line per card that uses the app's words ("Safe to format", "1 file failed on Working SSD"), a table per card, then the clip table.
- **The clip table:** for each media file, the name, size, duration, codec, resolution, frame rate and start timecode, where AVFoundation can read them. Read these from the **primary copy, never from the card**. Leave a cell blank when a format isn't readable (R3D, ARRIRAW and BRAW usually aren't). Never fail a report over it.
- **Thumbnails:** optional (a checkbox in Project Settings, default on), made with `QLThumbnailGenerator` from the primary copy. One per clip, at most 400 per report. Above that, add none and say why.
- **PDF:** made from the HTML with WebKit's PDF export (a system framework), so the two always match. An optional production logo (an image I pick in Project Settings) goes in the header of both.
- **Where reports go:** a `_Reports` folder at the project level on each drive, for example `Working SSD/Riverwalk Brand Film/_Reports/2026-12-06 Day 01/A001.pdf`. **Never inside a card folder.** Backups copy the card folder from the primary, and a report there would be copied as footage and upset the hash check. Check that the template can't put `_Reports` inside a card folder.
- **When:** a card's report is written when the card reaches "Safe to format" (or when it finishes with failures, marked as such). A day report is written from **File ▸ Export Day Report…** and from the board header. Writing reports runs in the background, at low priority, and never holds up the queue.
- **Card inspector:** a "Report" line with **Show in Finder** once there is one.

**Tests:**
- The report model from a finished fake project matches its legs exactly: counts, bytes, hash check and failures.
- The HTML contains every card and every failure, and parses as XML-clean enough for a basic check (no unescaped `<` or `&` from file names; test with a file called `A&B <1>.mov`).
- Reports land under `_Reports` on every drive and never inside a card folder. A backup run after a report exists doesn't copy the report.
- Failing to make a thumbnail or read clip metadata still produces a report.

## Phase 7: concurrent copies

**The problem.** `QueueViewModel` runs one job at a time ("Exactly one job is ever running" at the top of the file). With a 256 GB card, an 800 MB/s reader, an SSD primary and two 250 MB/s hard-drive backups, VeriCopy takes about 75 minutes per card. Writing to all three at once takes about 35. And while backups run, the reader is idle.

**This phase lifts the "one job at a time" rule in a limited way. It doesn't lift the rule on `TransferEngine.swift`.** Each `TransferJob` already gets its own `TransferEngine` instance in `QueueViewModel.run(_:)`, so separate jobs may be able to run side by side without changing the engine. Reading the card once and writing every drive at the same time *would* need an engine change. That's out of scope.

**Stop before writing code in this phase.** Write a design note (`DIT_PARITY_PHASE7.md`) and wait for my approval. It must answer:

1. **The rule for when two jobs may run at once.** My proposal; change it if the code says otherwise:
   - Only Visual Ingest jobs run concurrently. A Classic or API job always runs alone, so Classic mode behaves exactly as today.
   - Two jobs never write the same volume at once.
   - Two jobs never read the same card at once.
   - No more than N jobs run at once (a setting, default 3).
   - With this rule, card 2's primary copy (card → SSD) runs while card 1's backups (SSD → HDD 1 and SSD → HDD 2) run, and each drive does one thing at a time.
2. **Every place that assumes one running job**, and what each becomes. At least: `currentJob`, the engine delegate callbacks (which assume they belong to the running job), `ProgressPump`, conflict prompts (ingest jobs shouldn't prompt, but if one does, prompts must queue one at a time), pause, resume, cancel and Stop Queue, the toolbar and menu bar views, `QueueStatusMonitor`, notifications, the keep-awake hold, When Done, `JobStore` and resume (several jobs interrupted at once), and the per-run summaries.
3. **What Classic mode shows when several jobs run.** For example: running jobs grouped at the top, and the speed shown as a total.
4. **What I'll see on the board.** Several active connectors with particles at once, each with its own speed. Keep it cheap: the frame rate must stay smooth with three active, and nothing animates when nothing runs.
5. **How a drive unplugged mid-run is handled** when it affects one of three running jobs, but not the other two.
6. **The tests that prove it** (below), and any you'd add.

**After I approve, build it behind a project setting**, "Copy to several drives at once" (off by default for now), and show the setting's effect on the drive tiles ("Copying A002 and B001 backups").

**Tests:**
- Card 2's primary runs at the same time as card 1's backups. Use slow fake drives (a throttled copy, or large files), and check from timestamps that the runs overlapped.
- Two jobs never write the same destination volume at once. Two jobs never read the same card at once.
- A Classic job always runs alone, and the ingest jobs wait for it.
- Pause, Cancel and Stop Queue act on every running job, and each ends in the right state.
- Quitting with three jobs running leaves three interrupted jobs that each resume correctly.
- With the setting off, everything is exactly as before: run the whole existing queue and ingest suites with it off.

## Order of work

Do the phases in order. After each one:

1. Run everything below. All of it must pass.
2. Commit with a clear message. One phase can be several commits, but each must build.
3. Update the README's Visual Ingest bullet in the same style as the rest.
4. Explain what you built, as asked at the top, and list anything you were unsure about.

Before you finish each phase, run:

- `swift build`
- `swift run -c release vericopy-selftest`
- `./Scripts/run_queue_test.sh`
- `./Scripts/run_ingest_test.sh`
- `./Scripts/build_app.sh`

## Done means

- [ ] A new card's primary copy runs before waiting backups, and Classic and API jobs keep their places.
- [ ] XXH3 and XXH128 match the official vectors, stream correctly, and are written to and checked in ASC MHL.
- [ ] Folders can use the reel name. A card in the wrong camera's slot is flagged, never reassigned for me.
- [ ] One project holds many shooting days, and old projects keep every path.
- [ ] The optional second read of a card catches a file that reads differently, and nothing is ever written to a card.
- [ ] Every safe-to-format card gets an HTML and PDF report with JSON beside it, in `_Reports`, never inside a card folder.
- [ ] With the setting on, copies to different drives run at the same time. No drive is written by two jobs at once, and Classic jobs still run alone.
- [ ] Projects, saved jobs and settings from before this work load and behave as before.
- [ ] All tests pass, and the app builds with `build_app.sh`.
