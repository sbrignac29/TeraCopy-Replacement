# Phase 7: concurrent copies — design note

Status: **approved and built.** Built behind the project setting "Copy to several drives at
once", off by default.

## The short version

- The queue keeps one ordered list, but it may start a Visual Ingest job while others run,
  as long as the new job **shares no drive or card with any running job**, and fewer than
  **N** jobs are running (a Settings value, default 3).
- **Each running job gets its own small "run" object.** It does what `QueueViewModel` does
  today for the single running job: it is the engine's delegate, owns the job's saved-state
  recorder, and answers its conflict prompts. `TransferEngine.swift` does not change: each job
  already gets its own engine, and the engine already takes any delegate.
- **Classic and API jobs, and jobs from projects with the setting off, run alone,** exactly as
  today. A running job of either kind holds the queue for its whole run.
- An unplugged drive interrupts only the jobs that use it. The others carry on.

The rest of this note answers your six questions.

---

## 1. When two jobs may run at once

### What each job uses

Each queued job is given a **resource list** when the queue considers starting it. This is
worked out from the job, not stored, so saved jobs need nothing new:

| Job | Reads | Writes |
|---|---|---|
| A card's copy to the primary (or to a backup when backups read the card) | the card | that drive |
| A backup reading the primary copy | the primary drive | the backup's drive |
| A one-file retry or top-up | the card or the primary, as now | that drive |
| A card re-read (Phase 5) | the card | nothing |
| Classic or API job | — | — (runs alone, see below) |

A **drive** is identified by its volume UUID (the same `volumeUUIDString` VeriCopy already
uses for destinations), with the mount point as a fallback when there is none. A **card** is
identified the same way, from the slot's `CardIdentity`.

### The rule

A ready job may start when all of these hold:

1. **It is a Visual Ingest job from a project with "Copy to several drives at once" on.**
   Anything else, meaning a Classic job, an API job or an ingest job from a project with the
   setting off, starts only when nothing else is running. While it runs, nothing else starts.
2. **No running job writes a drive it writes.** One writer per volume. This keeps the ExFAT
   media drives on one stream of file creations: they manage about 100 per second, and
   parallel writers to one ExFAT drive measured *slower* (36 files/s with 8 writers, against
   99 with 1).
3. **No running job reads the card it reads.** One reader per card. This also covers the card
   re-read: it never overlaps that card's own copies.
4. **No running job writes a drive it reads, or reads a drive it writes**, unless that drive
   is solid-state. This is the one change I'd make to your proposal. With an SSD primary,
   card 2 writing to the SSD while card 1's backups read from it is fine. On a spinning
   primary, reading and writing at once makes the heads seek back and forth, and both jobs
   get slower than running one after the other. VeriCopy can ask IOKit whether a drive is
   solid-state (the "Medium Type" a disk reports). **If it can't tell, it treats the drive as
   spinning**, the cautious choice. Two jobs *reading* the same drive is allowed.
5. **Fewer than N jobs are running.** N is a Settings value (default 3, range 1 to 4). With
   N = 1 the queue behaves exactly as today.

Your example works under this rule: card 2's primary copy (card 2 → SSD) runs while card 1's
backups (SSD → HDD 1 and SSD → HDD 2) run. Each hard drive is written by one job, the SSD is
written by one job and read by two, and each card is read by one job.

### Order and fairness

- The queue still walks the list **top to bottom**, and starts every job the rule allows.
- A job that can't start yet keeps its claim: **a job lower down may not start if it would
  use a drive or card that a blocked job above it is waiting for.** Without this, a steady
  stream of small jobs could keep starving a big one. With it, the waiting job gets the drive
  as soon as it's free.
- A job that must run alone (Classic, API, or setting off) is a **barrier**. Nothing below it
  starts until it has run. It starts when everything above it has finished. Classic jobs
  therefore keep their places, and the ingest jobs wait for them.
- Phase 1's ordering is unchanged: a card job is still placed ahead of waiting backups.
  `queueFloor`, the position below which jobs can't be moved, becomes "just below the lowest
  running job" rather than "just below the one running job".
- Running jobs are listed in the order they started, at the top, as the running job is today.

### Where the setting lives

- **Project Settings ▸ Checks: "Copy to several drives at once"**, off by default. Only
  projects with it on take part.
- **Settings ▸ General: "Run up to N copies at once"**, default 3. It only matters for
  projects with the setting on.

---

## 2. Every place that assumes one running job

| Today | Becomes |
|---|---|
| `QueueViewModel` header: "Exactly one job is ever running" | Rewritten to describe the rule above. |
| `currentJob` (published, one job) | `runningJobs: [TransferJob]`, in start order. `currentJob` stays as the most recently started running job, so nothing that reads it breaks during the change; each user is then moved to `runningJobs` (below). |
| `run(_:)` sets up the engine, recorder and progress, then awaits the engine | Moved into a new `JobRun` class, one per running job: it owns the engine, the `JobRecorder` and the job, and **is the engine's delegate**. `QueueViewModel` keeps `runs: [UUID: JobRun]`. |
| Engine delegate callbacks (`engineDidUpdate`, `engineDidUpdateProgress`, `engineDidBeginVerificationPhase`, `engineResolveConflict`) route to `currentJob` | Implemented on `JobRun`, so each engine talks to its own job. Today the callbacks don't say which job they're for, which is why they can't stay on the shared queue object. No engine change: `engine.run(… delegate:)` already takes any delegate. |
| `ProgressPump` | Nothing to change: each engine run makes its own pump. |
| `recorder` (one `JobRecorder`) | One per `JobRun`. `suspendForTermination()` freezes every run's recorder, then suspends the store. |
| Conflict prompt (`conflict`, one at a time) | A **queue of prompts**: the sheet shows the first, and the next appears when it's answered. Ingest jobs replace without asking (`replacesExisting`), and a Classic job always runs alone, so in practice at most one prompt can be waiting. The queue of prompts is a guard against any case I haven't thought of. Cancelling a job answers only that job's prompt. |
| `drainQueuedJobs()`: run the next job, await it, repeat | A scheduler loop. After any job starts or ends, or the list changes, it starts every job the rule allows, then waits for the next change. The run ends when nothing runs and nothing is owed, exactly as `endQueueRun()` decides today. |
| `pauseCurrent()` / `resumeCurrent()` | **Pause All** and **Resume All** act on every running job. The menu and toolbar items keep their places. Pausing one job from its row in Classic mode also works. While anything is paused, nothing new starts. |
| `cancelCurrentJob()` | **Job ▸ Cancel** cancels the selected job if it's running, otherwise every running job. Each job ends in its own state (cancelled, with its saved state forgotten, as today). The other jobs' records are untouched. |
| `stopQueue()` | Unchanged meaning: nothing new starts, and the running jobs are cancelled. (Correction: an earlier draft of this note said Stop Queue lets the running job finish today. It doesn't: it cancels it. Its real behaviour is kept, now for every running job, which is also what the Phase 7 tests ask for.) |
| `card re-read` runner (`runCardReread`) | Moves into `JobRun` too, so a re-read can run beside a backup. It still reads only the card, and the rule never lets it overlap another job on the same card. |
| Toolbar (`MainToolbar`, uses `currentJob`) | Shows the total for all running jobs: combined progress, summed speed, and the longest remaining time. With one job it looks exactly as today. |
| Menu bar panel (`MenuBarView`, uses `currentJob`) | Lists each running job with its own bar and speed (up to N rows), and a total line. |
| `QueueStatusMonitor` (`runningJobState` from the one current job) | `.running` if any job runs, `.paused` only if every running job is paused. It watches `runningJobs` instead of `currentJob`. |
| Notifications | Per-job notifications are unchanged; each job still sends its own when it finishes. The end-of-queue roll-up fires when the last job finishes, from `completedThisRun`, which now fills in finish order. |
| Keep-awake hold (`reconcileKeepAwake`) | Unchanged. It follows `queueActive`, which stays true while any job runs. |
| When Done (sleep, shut down, quit) | Unchanged in meaning: decided once, when the whole run ends, from all its summaries. It can't fire while any job is still running, because the run hasn't ended. |
| `JobStore` / resume | Already keyed per job, so several saved jobs are fine. A quit with three jobs running leaves three saved records and three interrupted jobs. Each resumes on its own; the queue applies the same rule when they run again. |
| Per-run summaries (`runSummaries`, `completedThisRun`) | Appended as each job finishes, so in finish order rather than list order. Nothing reads their order. |
| Speed estimate seeds (`estimatorSeed`, stored per destination) | Unchanged: per drive, and one writer per drive. |
| `interruptForLostDrive` (stops the whole queue) | Interrupts only the jobs that use the missing drive; see section 5. |
| Visual Ingest: `liveLeg(in:current:)`, `JobObserving(job: queue.currentJob)` in the board, sidebar rows, inspector and `RunStrip` | `liveLegs(in:)` returns every running leg of the project, and the views observe all running jobs, not just one. `chipStatus`, `visual(of:)` and the connectors take the set. |
| Local API (`queueActive`, per-job status) | Already per job. A job's status reads "running" when it runs, whatever else does. No API change. |

---

## 3. What Classic mode shows

- **Running jobs are grouped at the top of the list**, under a small "Running" heading when
  there is more than one. Each row keeps its own bar, speed and time left, as the one
  running job's row does today.
- **Toolbar and footer:** "3 copying · 612 MB/s · about 18 min left". The bar is all
  running jobs' bytes together, the speed is their total, and the time left is the longest
  job's.
- **Statistics view:** shows the selected job, as now. A selected job that's running shows
  its own figures.
- **A Classic job never runs alongside anything**, so someone who only uses Classic mode sees
  exactly what they see today.

---

## 4. What the board shows

- **Every running leg's connector is active at once**, each with its own particles and its
  own speed label next to its card, for example "A002 → Working SSD · 410 MB/s".
- **Drive tiles** say what is happening on them: "Copying A002 and B001 backups", or
  "Writing A002 · reading for 2 backups" on an SSD primary.
- **Keeping it cheap:**
  - One `TimelineView` drives the whole connector layer, as today, so three active connectors
    still mean one redraw per frame, not three.
  - Each connector is capped at the same small number of particles it has now.
  - The timeline is paused whenever no leg is active, so nothing animates when nothing runs.
  - Reduce Motion and the animation setting work as today: connectors show their state
    without moving particles.
  - Speed labels update from the jobs' coalesced progress (15 times a second at most), not
    from each frame.
  - I'll check the frame rate with three active connectors on a large project, using
    Instruments' frame timing, and report the figures.

---

## 5. A drive unplugged during a run

Today an engine that loses its folder reports `driveLost`; the queue interrupts that job,
saves its record, **and stops the whole queue**. With several jobs running:

- **Only the jobs that use the missing drive or card stop.** Each is interrupted with its
  saved state, exactly as one job is today, and its leg shows "Resume" on the board.
- **The other jobs carry on.** The queue keeps running.
- **Jobs waiting to start that need the missing drive** don't start, and aren't treated as
  failures. On the board their legs show "waiting for the drive", as they do today when a
  drive isn't plugged in. When the drive comes back, the existing mount-watching starts them
  (`volumesChanged`), and interrupted jobs resume from the board or the Classic list.
- **One alert names only the affected jobs**, for example "Shuttle HDD was unplugged. The copies
  of A002 and B001 to it stopped; reconnect it and press Resume. The other copies are still
  running."
- **For a Classic job, nothing changes:** it runs alone, so losing its drive still stops the
  queue, as today.

---

## 6. Tests

Everything in your list, plus some I'd add. Each overlap test uses **sparse disk images** as
drives and about 300 MB per card, so each copy takes long enough (around a second or more)
to tell from timestamps whether two ran at the same time.

**Your list:**

1. **Overlap:** card 2's primary runs while card 1's backups run. This is shown from each
   leg's start and finish times.
2. **One writer per drive, one reader per card:** a recorder logs every job's start and
   finish with its resources, and the test checks that no two overlapping runs share a
   written volume or a card.
3. **Classic runs alone:** a Classic job queued between ingest jobs runs with nothing else
   running, and the ingest jobs below it wait.
4. **Pause, Cancel and Stop Queue with three jobs running:** each job ends in the right state.
   Pause All pauses all three, Cancel ends all three as cancelled with no saved records, and
   Stop Queue starts nothing new.
5. **Quit with three running:** three interrupted jobs, three saved records, each resumes
   correctly and ends verified.
6. **Setting off:** the whole existing queue and ingest suites run unchanged with the setting
   off. With N = 1 they pass too.

**I'd add:**

7. **The rule on its own:** a pure function `canStart(job, running:, waitingAbove:)` tested
   against a table of cases, covering an SSD versus spinning primary, an unknown drive type, a
   barrier job, and the blocked-job claim that prevents starvation.
8. **No starvation:** a large job blocked on a drive still starts before smaller jobs below
   it that want the same drive.
9. **Drive unplugged:** detaching one disk image mid-run interrupts only the job writing to it.
   The other two finish and verify, and the interrupted one resumes once the image is
   reattached.
10. **Card re-read with backups:** a card's re-read overlaps another card's backup but never its
    own card's copy.
11. **Phase 1 ordering still holds:** a new card's copy still goes ahead of waiting backups,
    and with the setting on it also starts at once if its drive is free.

---

## What this phase does not do

- **It doesn't read a card once and write all drives in one pass.** That needs a change to
  `TransferEngine`, and your prompt rules it out.
- **It doesn't copy files concurrently within one job.** That's still one stream per job,
  for the ExFAT reason above.

## What I'd like you to decide

1. **The SSD rule (point 4 in section 1).** Should a drive that is being written also be
   readable by other jobs only when it's solid-state? This is my proposal.
2. **Stop Queue with jobs running.** It cancels them, as it cancels the one running job
   today (see the correction in section 2).
3. **N:** a default of 3, with Settings allowing 1 to 4.
