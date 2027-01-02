import Foundation
import SwiftUI
import Combine
import Store
import Transcriber
import CoachingEngine
import CaptureKit
import os

private let anthropicKeyName = "anthropic-api-key"
private let logger = Logger(subsystem: "com.debrief.app", category: "environment")

@MainActor
final class AppEnvironment: ObservableObject {
    let db: AppDatabase
    let prompts: PromptStore
    @Published private(set) var coaching: CoachingService
    let coordinator: RecordingCoordinator
    @Published var callDetected = false
    @Published var recoverableSessions: [URL] = []
    /// Sessions whose audio is still on disk, unfinalized: the transcript has gaps (or the app
    /// died before the directory was closed). Derived from disk so it survives a relaunch.
    @Published var sessionsWithKeptAudio: Set<Int64> = []
    // Stop-form fields shared by the menu-bar popover and the in-window recording bar,
    // so metadata typed in one surface isn't lost when the recording is stopped from the
    // other (both bind to these instead of keeping private @State). roundType stays sticky
    // across recordings; company/notes are cleared on stop.
    @Published var recordCompany = ""
    @Published var recordRoundType: RoundType = .behavioral
    @Published var recordNotes = ""
    /// Grading criteria for the interview being recorded, pre-filled from a planned call.
    /// Cleared with company/notes on stop. It reaches `SessionMetadata`, and through it the
    /// session row at insert time — which is what puts it in front of the FIRST debrief.
    @Published var recordCriteria = ""

    /// Interviews read from the calendar hand-off file, offered as pre-fills when
    /// starting a recording. Empty is the normal case, not an error.
    @Published var upcoming: [UpcomingInterview] = []

    /// Calls the user planned ahead of time (Store's `plannedCall` table), offered in the
    /// same pre-fill menu as the calendar entries and shown as a small upcoming list.
    @Published private(set) var plannedCalls: [PlannedCall] = []
    /// Every plan still in the table (up to the 30-day purge), for the recovery prompt only:
    /// a recording recovered days later must still find the plan it was kept for.
    @Published private(set) var recoveryPlans: [PlannedCall] = []

    /// The planned call whose metadata is currently in the stop-form, if any. Consumed at
    /// stop: the row is deleted only once its finalize has actually produced a session id.
    /// Not published — nothing renders it, and it must not survive a stop. Readable (not
    /// writable) inside the module so tests can assert on the claim itself: every way of
    /// releasing it is invisible from the outside until a stop happens.
    private(set) var appliedPlannedCallId: Int64?

    /// The "Plan a call" sheet's draft, presented by MainWindow. Lives here rather than as
    /// view @State because the menu-bar popover opens it too, and a `MenuBarExtra` window
    /// cannot reliably present a sheet of its own — it opens the main window instead.
    @Published var planningCall: PlannedCallDraft?

    /// The selectable round types, for every picker that is drawn from `env`. Cached because
    /// listing them reads the prompts directory, which those views were doing in `body` — on
    /// every redraw. Refreshed at launch, when a recording starts, after an edit in Settings →
    /// Interview types, as a surface that offers the list appears, and whenever the app comes
    /// to the front — which is where you are after adding a file to the folder by hand.
    @Published private(set) var roundTypes: [RoundType] = []

    func refreshRoundTypes() {
        let current = prompts.availableRoundTypes()
        if current != roundTypes { roundTypes = current }
    }

    func refreshPlannedCalls() {
        plannedCalls = (try? db.plannedCalls()) ?? []
        // ponytail: reuses the 24h-grace query with the clock wound back 29 days.
        recoveryPlans = (try? db.plannedCalls(now: Date().addingTimeInterval(-29 * 86_400))) ?? []
        refreshCompanies()
    }

    /// Every company name a `CompanyField` offers: recorded companies ranked active-first
    /// (Store's `companySuggestions`), then planned-call companies not yet recorded. The one
    /// source for all completion surfaces. Refreshed with the planned calls, after every
    /// finalize, and by views that rename, delete, or change a company's status.
    @Published private(set) var companySuggestions: [String] = []

    func refreshCompanies() {
        companySuggestions = CompanyNames.merge(recorded: (try? db.companySuggestions()) ?? [],
                                                planned: plannedCalls.map(\.companyName))
    }

    /// What to store for a typed company name — see `CompanyNames.canonical`. Every write
    /// path (stop, recovery, plan save, session rename) goes through it, so a differently
    /// cased spelling never splits a pipeline even when no suggestion was picked.
    func canonicalCompany(_ typed: String, current: String? = nil) -> String {
        CompanyNames.canonical(typed, in: companySuggestions, current: current)
    }

    /// Creates or updates a planned call from the sheet's draft, then refreshes the list.
    ///
    /// An update that matches no row means the plan was consumed by a finalize while its
    /// editor was open — which is not rare, since the sheet is modal to the window and a call
    /// can end at any time. Dropping the edit there would silently discard whatever was just
    /// typed, so the draft is re-inserted as a new plan instead: a duplicate row is trivially
    /// deletable, lost typing is not recoverable.
    ///
    /// Throws when the write fails, so the sheet can say so and stay open.
    func savePlannedCall(_ draft: PlannedCallDraft) throws {
        var plan = draft.plannedCall
        plan.companyName = canonicalCompany(plan.companyName)
        do {
            if try plan.id == nil || !db.updatePlannedCall(plan) {
                var fresh = plan
                fresh.id = nil
                _ = try db.insertPlannedCall(fresh)
            }
        } catch {
            logger.error("could not save planned call: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        refreshPlannedCalls()
    }

    func deletePlannedCall(id: Int64) {
        try? db.deletePlannedCall(id: id)
        if appliedPlannedCallId == id { appliedPlannedCallId = nil }
        refreshPlannedCalls()
    }

    /// Undo for a pre-fill. Applying a plan is otherwise a one-way latch: it arms a rubric
    /// this interview will be graded on and marks a row for deletion at stop, and until this
    /// existed the only exit from a mis-click mid-call was to record the wrong plan's
    /// criteria and lose that plan. Leaves company/round/notes alone — those are visibly
    /// editable in the form; the criteria and the claim are the invisible half.
    func clearAppliedPlan() {
        recordCriteria = ""
        appliedPlannedCallId = nil
    }

    /// Prefers EventKit (live macOS Calendar, including a synced Google account) over the
    /// `upcoming.json` hand-off, falling back to the file when the calendar isn't
    /// authorized, isn't configured (no `interviewCalendarID` in Settings), or is simply
    /// empty right now — so an unconfigured install behaves exactly as before.
    ///
    /// Synchronous end to end: `CalendarEvents.upcoming(calendarID:...)` and
    /// `EKEventStore.events(matching:)` never await, which matters because this must run
    /// before `startRecording`'s first `await` so the pre-fill list is ready before the
    /// form renders (see the comment on `startRecording`). Do not add an `await` here.
    func refreshUpcoming() {
        let calendarID = UserDefaults.standard.string(forKey: "interviewCalendarID") ?? ""
        if CalendarEvents.isAuthorized, !calendarID.isEmpty {
            let knownRoundTypes = prompts.availableRoundTypes().map(\.rawValue)
            let fromCalendar = CalendarEvents.shared.upcoming(calendarID: calendarID,
                                                               knownRoundTypes: knownRoundTypes)
            if !fromCalendar.isEmpty {
                upcoming = fromCalendar
                return
            }
        }
        upcoming = UpcomingInterviews.load()
    }

    /// Pre-fills the stop-form fields from a scheduled interview. The round type is
    /// adopted only if the prompt store has an overlay for it — RoundType accepts any
    /// string, but the Picker binds by tag, so an unknown value would blank the control.
    func apply(_ item: UpcomingInterview) {
        recordCompany = item.company
        recordNotes = item.notes ?? ""
        recordCriteria = ""
        appliedPlannedCallId = nil
        if let raw = item.roundType {
            let candidate = RoundType(rawValue: raw)
            refreshRoundTypes()
            if roundTypes.contains(candidate) {
                recordRoundType = candidate
            }
        }
    }

    /// Pre-fills the stop-form from a planned call, and remembers which plan it came from so
    /// the row can be consumed once the recording has actually become a session.
    ///
    /// Unlike the calendar path this adopts the round type unconditionally: it was picked
    /// from `availableRoundTypes()` in the sheet, so it is known to have an overlay — and
    /// keeping a stale one would silently grade the interview on the wrong rubric.
    func apply(_ plan: PlannedCall) {
        refreshRoundTypes()   // the sheet may have offered a type newer than the cached list
        recordCompany = plan.companyName
        recordRoundType = plan.roundType
        recordNotes = Self.contextNotes(role: plan.role, notes: plan.notes)
        recordCriteria = plan.customInstructions
        appliedPlannedCallId = plan.id
    }

    /// Folds the role into the notes the debrief reads, rather than adding a session column
    /// for it: the LLM needs to know what job the interview was for, and nothing queries it.
    /// Kept pure and static so both pre-fill surfaces (stop-form and recovery) fold it the
    /// same way, and so the empty cases are testable without driving SwiftUI.
    static func contextNotes(role: String, notes: String) -> String {
        let role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !role.isEmpty else { return notes }
        return notes.isEmpty ? "Role: \(role)" : "Role: \(role) — \(notes)"
    }

    // Which tab MainWindow shows. Lives here so a view can navigate to another tab —
    // PipelineView jumping to a session — without plumbing a Binding through the hierarchy.
    @Published var selectedTab: MainTab? = .sessions
    /// A session to select once SessionsView appears. Set by `revealSession`; SessionsView
    /// consumes and clears it. Needed because the tab switch rebuilds SessionsView from
    /// scratch, so the selection can't simply be handed to a live instance.
    @Published var sessionToReveal: Int64?

    /// Pipeline's navigation stack (the company overview drill-in). Here rather than view
    /// @State because MainWindow's tab `switch` destroys PipelineView: an overview row jumps
    /// to Sessions, and coming back should land on the same company, not the top list.
    @Published var pipelinePath: [CompanyRoute] = []

    /// Jump to a session from anywhere (the Pipeline's round cells and company overview).
    func revealSession(_ id: Int64) {
        sessionToReveal = id
        selectedTab = .sessions
    }

    // Re-coach state lives here, not in SettingsView, because MainWindow switches tabs with a
    // `switch` that DESTROYS the settings view. As view @State this progress vanished on any
    // tab switch while the run kept going — and coming back re-enabled the button, letting a
    // second concurrent run start over the same sessions. Here it survives navigation and
    // `recoachTask != nil` is a global "already running" interlock.
    @Published private(set) var recoachProgress: (done: Int, total: Int)?
    @Published private(set) var recoachOutcome: RecoachOutcome?
    private var recoachTask: Task<Void, Never>?

    var isRecoaching: Bool { recoachTask != nil }

    /// Terminal state of a re-run, so "finished clean", "finished with failures", and "you
    /// stopped it" don't collapse into one line of grey text.
    struct RecoachOutcome: Equatable {
        let text: String
        let symbol: String
        let isProblem: Bool
    }

    /// Re-coaches every past session on the current rubric, publishing progress as it goes.
    /// No-op if either sweep is already in flight.
    func startRecoach() {
        guard !isSweeping else { return }
        recoachOutcome = nil
        retryOutcome = nil
        recoachProgress = (0, 0)
        recoachTask = Task { [weak self] in
            guard let self else { return }
            let errors = await self.coaching.recoachAll { done, total in
                self.recoachProgress = (done, total)
            }
            let total = self.recoachProgress?.total ?? 0
            let done = self.recoachProgress?.done ?? 0
            // Progress is the authority, not Task.isCancelled: cancelling after the last
            // session already finished still sets isCancelled, which reported a nonsense
            // "Stopped after 11 of 11" and swallowed the failure count.
            self.recoachOutcome = Self.outcome(total: total, failed: errors.count,
                                               cancelled: done < total, completed: done)
            self.recoachProgress = nil
            self.recoachTask = nil
        }
    }

    func cancelRecoach() { recoachTask?.cancel() }

    // "Retry pending debriefs", here for the same reason as the re-run above.
    @Published private(set) var isRetryingPending = false
    @Published private(set) var retryOutcome: RecoachOutcome?

    /// Either sweep is running. They exclude each other: whichever reached a session second
    /// would hit `coach()`'s claim, bail, and report it as handled.
    var isSweeping: Bool { isRecoaching || isRetryingPending }

    /// Retries every session still owed a debrief. No-op if either sweep is already in flight.
    func startRetryPending() {
        guard !isSweeping else { return }
        isRetryingPending = true
        retryOutcome = nil
        Task {
            let failed = await coaching.retryAllPending().count
            retryOutcome = failed == 0
                ? .init(text: "All caught up", symbol: "checkmark.circle.fill", isProblem: false)
                : .init(text: "\(failed) failed — see the sessions list",
                        symbol: "exclamationmark.triangle.fill", isProblem: true)
            isRetryingPending = false
        }
    }

    /// Result of the last "Export all now" / folder-picked backfill run, surfaced in Settings.
    /// nil until a batch export has completed at least once.
    @Published var exportResult: String?

    /// Exports every session with a transcript to `dir`, off the main thread (many small
    /// file writes). Publishes the outcome to `exportResult` rather than discarding it, so a
    /// failed batch (e.g. an unwritable folder) doesn't silently look like success.
    func exportAllSessions(to dir: URL) {
        let coaching = self.coaching
        Task.detached { [self] in
            let errors = coaching.exportAll(to: dir)
            await MainActor.run {
                self.exportResult = errors.isEmpty
                    ? "Export complete"
                    : "Export finished with \(errors.count) error\(errors.count == 1 ? "" : "s") — check the folder is writable"
            }
        }
    }

    static func outcome(total: Int, failed: Int, cancelled: Bool, completed: Int) -> RecoachOutcome {
        if total == 0 {
            return .init(text: "No sessions with transcripts to re-run", symbol: "info.circle", isProblem: false)
        }
        if cancelled {
            // Report failures too — the cancelled branch used to return first and hide them.
            let failures = failed > 0 ? " \(failed) of those failed." : ""
            return .init(text: "Stopped after \(completed) of \(total).\(failures) The rest keep their old debriefs.",
                         symbol: "stop.circle", isProblem: true)
        }
        if failed > 0 {
            return .init(text: "\(total - failed) re-run, \(failed) failed — see the sessions list",
                         symbol: "exclamationmark.triangle.fill", isProblem: true)
        }
        return .init(text: "Done — \(total) session\(total == 1 ? "" : "s") re-run on the current rubric",
                     symbol: "checkmark.circle.fill", isProblem: false)
    }

    func clearRecordMetadata() { recordCompany = ""; recordNotes = ""; recordCriteria = "" }

    /// Single stop path shared by the two Stop buttons and call-end auto-stop.
    ///
    /// The form is read and cleared *before* the await, not after: stopping now takes as long
    /// as the recorders and the last in-flight decode, and the next interview can be started
    /// and typed into during that window. Clearing afterwards wiped the company the user had
    /// just entered for the new recording.
    func stopAndDebrief() async {
        let typed = canonicalCompany(recordCompany)
        let name = typed.isEmpty ? Company.placeholderName : typed
        let metadata = SessionMetadata(company: name, roundType: recordRoundType,
                                       notes: recordNotes, customInstructions: recordCriteria)
        // Read with the rest of the form and cleared before the await, for the same reason:
        // the next interview can be started and pre-filled during the stop, and it must not
        // inherit — or lose — this one's plan.
        let plannedCallId = appliedPlannedCallId
        appliedPlannedCallId = nil
        clearRecordMetadata()
        let job = await coordinator.stopAndFinalize(metadata: metadata)
        consumePlan(plannedCallId, after: job)
    }

    /// Deletes a planned call once its recording has actually become a session — never
    /// before. `stopAndFinalize` returning only means the audio is on disk; the finalize
    /// behind it can still fail (no speech transcribed, and `runFinalize` then deletes the
    /// session row it had inserted). Consuming the plan at stop would throw away the
    /// company, round type and grading criteria for a call that still needs recovering.
    ///
    /// Runs as a detached follow-up rather than blocking the caller: stopping is deliberately
    /// non-blocking so the next interview can start while this one is transcribed.
    /// The job lookup inside `awaitFinalize` is why this Task is started at stop time and not
    /// later: a *dismissed* job is unknown to the coordinator and reports nil. Dismissal
    /// requires a finished job and a click, both on the main actor, long after this Task has
    /// been enqueued — and if it ever did lose the race, the plan is kept, not wrongly eaten.
    private func consumePlan(_ id: Int64?, after job: UUID?) {
        guard let id, let job else { return }
        planConsumptions.append(Task { [weak self] in
            guard let self, await self.coordinator.awaitFinalize(job) != nil else { return }
            // A session that landed with gaps is retried by deleting it and recovering the
            // audio, and that prompt pre-fills from the plan — so the plan stays until then.
            guard let finished = self.coordinator.finalizeJobs.first(where: { $0.id == job }),
                  finished.failure == nil else { return }
            self.deletePlannedCall(id: id)
        })
    }

    /// Every consume follow-up in flight, not just the newest. Kept at all so tests can await
    /// the *decision*: an assertion that a plan was NOT deleted passes vacuously whenever the
    /// task simply hasn't run yet.
    ///
    /// An array rather than a single `Task?` because finalizes overlap by design — stop
    /// interview A, start B, stop B. Be aware this is **not** pinned by a test, and can't
    /// easily be: jobs drain through one serial chain, so consumes resolve in enqueue order
    /// and awaiting only the newest happens to await the rest as a side effect. That is a
    /// coincidence of the current queue, not a contract — and the cost of relying on it is a
    /// plan that is never deleted.
    private var planConsumptions: [Task<Void, Never>] = []

    /// Drains and awaits them all, re-checking afterwards — a consume that finishes can be
    /// followed by another appended while we were suspended.
    func awaitPlanConsumption() async {
        while !planConsumptions.isEmpty {
            let pending = planConsumptions
            planConsumptions = []
            for task in pending { await task.value }
        }
    }

    /// Single start path shared by the two Record buttons and the notification's
    /// Record action; clears the call-detected notification so it can't be
    /// clicked again mid-recording. Refreshes `upcoming` here — not at each call
    /// site — so all three paths (menu-bar button, in-window button, call-detected
    /// notification) populate the same array, not just whichever caller remembered
    /// to ask. That array feeds the "From calendar" menu rendered by
    /// `RecordingControls`, which both MenuBarView and MainWindow embed, so the
    /// menu itself is shown consistently in whichever surface is visible — this
    /// refresh alone does not make a menu appear anywhere it isn't already wired
    /// up. Must run before any `await` so the list is populated by the time the
    /// UI renders the recording state.
    func startRecording() async {
        refreshUpcoming()
        refreshPlannedCalls()
        refreshRoundTypes()
        alerts?.clear()
        await coordinator.startRecording()
    }

    private let alerts: CallAlerting?
    private let recordingsRoot: URL
    // 5s start confirmation (was 10) so a browser-tab Meet — which has no meeting-app signal
    // to skip the window — alerts in ~6-8s instead of ~20s. End confirmation stays at 10s:
    // it's the tolerance for a transient mic-free blip mid-call, and firing early would
    // truncate the recording. Zoom/Teams still start instantly (meeting app skips the window).
    private var detector = CallDetector(confirmation: 5, endConfirmation: 10)
    private var detectTimer: Timer?
    private var healthTimer: Timer?
    private var meterTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    init(db: AppDatabase, prompts: PromptStore, coaching: CoachingService, coordinator: RecordingCoordinator, alerts: CallAlerting? = nil,
         recordingsRoot: URL = RecordingStore.recordingsRoot()) {
        self.db = db
        self.prompts = prompts
        self.coaching = coaching
        self.coordinator = coordinator
        self.alerts = alerts
        self.recordingsRoot = recordingsRoot
        // coordinator is a nested ObservableObject (a plain `let`, not @Published),
        // so its own @Published changes (phase, jobs, streamWarning) don't propagate to views
        // observing AppEnvironment unless forwarded here. That makes every one of them a
        // redraw of the whole app, so nothing that changes continuously may be @Published on
        // the coordinator: the level meters are separate `StreamLevel` objects for that reason.
        coordinator.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        // A finished job may have consumed a recoverable directory (or failed and kept one),
        // and there is no longer a phase returning to .idle to hang that rescan off.
        //
        // `receive(on:)` is load-bearing, not tidiness: @Published delivers synchronously
        // *inside* the mutation, which happens while runFinalize is still on the stack — its
        // `defer` has not released the directory claim yet, so a rescan there would still see
        // the dir as active and drop it. A failed finalize would then keep telling the user to
        // discard its audio from a recovery prompt that no longer lists it.
        coordinator.$finalizeCompletions.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshRecoverables()
                self?.refreshCompanies()   // a finalize may have created a company
            }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refreshRoundTypes() }.store(in: &cancellables)
        // Launch-time reclaim of debriefs whose process died mid-call. `running` is excluded
        // from every sweep, so without this they would never be retried. Safe here because
        // nothing in this process can be coaching yet.
        _ = try? db.resetRunningCoaching()
        // Same launch sweep, different orphan: `plannedCalls()` only filters old rows, so a
        // plan for a call that was never recorded drops off every surface after 24h while
        // staying in the table — including the surface with its delete button.
        _ = try? db.purgeStalePlannedCalls()
        finishPendingDeletions()
        ClaudeCodeCLIClient.removeStaleScratch()
        Self.upgradeStoredModels()
        refreshRecoverables()
        refreshPlannedCalls()
        refreshRoundTypes()
        startTimers()
    }

    /// Directories a crashed launch left behind, minus the ones this launch is already using.
    /// Two filters, and they answer different questions: `activeDirs` is the coordinator's
    /// authority on what is claimed *right now*, and the manifest's session id catches a dir
    /// whose transcript already landed in a *previous* launch — recovering that would insert
    /// the same interview twice.
    ///
    /// The second filter asks whether that session has a *transcript*, not whether the row
    /// exists: a crash between the session insert and the segment insert leaves an empty row,
    /// and treating that as "already recovered" would hide the only remaining copy of the
    /// interview — the audio — behind a row the coaching sweeps skip for having no transcript.
    func refreshRecoverables() {
        let active = coordinator.activeDirs
        var kept = Set<Int64>()
        recoverableSessions = RecordingStore.unfinalizedSessions(root: recordingsRoot).filter { dir in
            guard !active.contains(dir.lastPathComponent) else { return false }
            guard let id = RecordingStore.readManifest(in: dir)?.sessionId else { return true }
            guard (try? db.sessionHasTranscript(id: id)) == true else { return true }
            // The start time has to agree as well as the id (see `finalizedDirectories`): ids
            // restart if the database is recreated, and the notice advises deleting the session.
            if let started = RecordingStore.readManifest(in: dir)?.startedAt,
               let date = (try? db.sessionDetail(id: id))?.session.date,
               abs(started.timeIntervalSince(date)) < 1 { kept.insert(id) }
            return false
        }
        if kept != sessionsWithKeptAudio { sessionsWithKeptAudio = kept }
    }

    /// Re-transcribes and persists an orphaned session directory (left behind by a
    /// crash) via the coordinator's finalizeFromDisk. Returns once the job is queued and
    /// the directory claimed — the rescan below drops it from the banner immediately, and
    /// the coordinator's completion signal rescans again when the job settles.
    /// `plannedCallId` is set when the recovery prompt was pre-filled from a planned call —
    /// a crashed session's plan is still in the table, and recovering it consumes the plan on
    /// exactly the same terms as a live stop does (only if a session id comes back).
    func recover(_ dir: URL, metadata: SessionMetadata, plannedCallId: Int64? = nil) async {
        let started = RecordingStore.readManifest(in: dir)?.startedAt ?? Date()
        let job = coordinator.finalizeFromDisk(dir: dir, startedAt: started, metadata: metadata)
        consumePlan(plannedCallId, after: job)
        refreshRecoverables()
    }

    func discard(_ dir: URL) {
        try? RecordingStore.deleteSession(at: dir)
        refreshRecoverables()
    }

    /// Deletes sessions along with their kept audio and exported markdown. The rows go first
    /// and stay gone: a file that can't be removed is logged, never a reason to keep a session
    /// the user deleted.
    func deleteSessions(_ ids: Set<Int64>) {
        for id in ids {
            let detail = try? db.sessionDetail(id: id)
            do {
                try db.deleteSession(id: id)
            } catch {
                logger.error("could not delete session \(id, privacy: .public): \(error, privacy: .public)")
                continue
            }
            guard let detail else { continue }
            deleteAudio(of: detail.session, id: id)
            if let dir = coordinator.exportDirectory() {
                do { try CoachingService.deleteExports(of: detail, in: dir) } catch {
                    logger.error("could not delete export of session \(id, privacy: .public): \(error, privacy: .public)")
                }
            }
        }
        refreshCompanies()
        // Deleting a row whose directory never reached `finalized: true` un-suppresses that
        // directory in the recovery scan (see `refreshRecoverables`). Show it now, so the
        // leftover audio is offered for discard rather than turning up at the next launch.
        refreshRecoverables()
    }

    /// Removes the session's finalized recording directory. One still claimed by a finalize
    /// job (its debrief is being written) is left alone until the queue drains, then removed.
    /// Marked first either way, so a quit or a failed removal is finished at the next launch.
    private func deleteAudio(of session: InterviewSession, id: Int64, afterFinalizes: Bool = false) {
        let dirs = RecordingStore.finalizedDirectories(sessionId: id, startedAt: session.date, root: recordingsRoot)
        for dir in dirs {
            do { try RecordingStore.markForDeletion(dir) } catch {
                logger.error("could not mark audio of session \(id, privacy: .public) for deletion: \(error, privacy: .public)")
            }
            if coordinator.activeDirs.contains(dir.lastPathComponent) {
                guard !afterFinalizes else { continue }
                Task {
                    await coordinator.awaitAllFinalizes()
                    deleteAudio(of: session, id: id, afterFinalizes: true)
                }
                continue
            }
            do { try RecordingStore.deleteMarkedSession(at: dir) } catch {
                logger.error("could not delete audio of session \(id, privacy: .public): \(error, privacy: .public)")
            }
        }
    }

    /// Launch sweep: removes audio the user deleted that an earlier launch didn't finish
    /// removing. Acts only on the marker `deleteAudio` left, never on a missing session row.
    private func finishPendingDeletions() {
        for dir in RecordingStore.directoriesPendingDeletion(root: recordingsRoot) {
            do { try RecordingStore.deleteMarkedSession(at: dir) } catch {
                logger.error("could not finish deleting \(dir.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            }
        }
    }

    // nonisolated so key resolution can run off the main thread; retained defensively —
    // the key is now a cheap SecretStore file read, no longer a Keychain call that
    // could block launch on an auth dialog (see SecretStore for why we left the Keychain).
    nonisolated static func resolveAPIKey() -> String {
        SecretStore.read(key: anthropicKeyName)
            ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? ""
    }

    /// Every model id Settings has offered and since dropped → the same tier's current id. A
    /// stored id matching no picker tag renders the picker blank while still being sent.
    nonisolated static let supersededModels = [
        "claude-opus-4-8": "claude-opus-5-6",
        "claude-opus-5": "claude-opus-5-6",
        "claude-opus-5-5": "claude-opus-5-6",
        "claude-fable-5-1": "claude-fable-5-2",
        "claude-sonnet-5": "claude-sonnet-5-6",
        "claude-sonnet-5-5": "claude-sonnet-5-6",
        "claude-haiku-4-5-20251001": "claude-haiku-5-5",
    ]

    /// Launch sweep, run from `init` — before Settings can render and before `live()` resolves
    /// the real LLM. Anything not in the table (a hand-typed CLI alias, say) is left alone.
    nonisolated static func upgradeStoredModels(in defaults: UserDefaults = .standard) {
        for key in ["coachingModel", "claudeCLIModel"] {
            if let successor = defaults.string(forKey: key).flatMap({ supersededModels[$0] }) {
                defaults.set(successor, forKey: key)
            }
        }
    }

    nonisolated static func resolveModel() -> String {
        UserDefaults.standard.string(forKey: "coachingModel") ?? AnthropicClient.defaultModel
    }

    /// Settings → Transcription. An unrecognized stored value falls back to the default.
    nonisolated static func resolveTranscriptionModel(in defaults: UserDefaults = .standard) -> WhisperModel {
        defaults.string(forKey: "transcriptionModel").flatMap(WhisperModel.init) ?? .accurate
    }

    nonisolated static func resolveLLM() -> CoachingLLM {
        let d = UserDefaults.standard
        // Subscription-backed path: shells out to the Claude Code CLI instead of billing an
        // API key. Falls back to the Anthropic client when the binary isn't found, so a
        // missing or moved CLI degrades to "needs an API key" rather than failing every
        // debrief with a spawn error.
        if d.string(forKey: "coachingProvider") == "claude_cli",
           let cli = ClaudeCodeCLIClient.locate(extraPath: d.string(forKey: "claudeCLIPath")) {
            return ClaudeCodeCLIClient(executable: cli,
                                       model: d.string(forKey: "claudeCLIModel").flatMap {
                                           $0.isEmpty ? nil : $0
                                       } ?? AnthropicClient.defaultModel)
        }
        if d.string(forKey: "coachingProvider") == "gemini" {
            return OpenAICompatibleClient(
                baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!,
                model: d.string(forKey: "geminiModel") ?? "",
                apiKey: SecretStore.read(key: "gemini-api-key") ?? "")
        }
        guard d.string(forKey: "coachingProvider") == "openai_compat" else {
            return AnthropicClient(apiKey: resolveAPIKey(), model: resolveModel())
        }
        let url = URL(string: d.string(forKey: "openAICompatBaseURL") ?? "") ?? URL(string: "http://localhost:11434/v1")!
        return OpenAICompatibleClient(baseURL: url,
                                      model: d.string(forKey: "openAICompatModel") ?? "",
                                      apiKey: SecretStore.read(key: "openai-compat-api-key") ?? "")
    }

    /// True when `baseURL` would carry the transcript and API key unencrypted over a network.
    nonisolated static func sendsUnencrypted(baseURL: String) -> Bool {
        guard let url = URL(string: baseURL), url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased() else { return false }
        return !["localhost", "127.0.0.1", "::1"].contains(host)
    }

    /// Resolve off the main thread. Retained defensively — the key is now a cheap SecretStore
    /// file read, no longer a Keychain call that could block the Settings UI on an auth dialog.
    func rebuildCoaching() {
        Task.detached { [self] in
            let llm = Self.resolveLLM()
            await MainActor.run { self.applyLLM(llm) }
        }
    }

    /// Swaps in a resolved coaching LLM. Kept separate from resolution so the initial
    /// (key-reading) resolution can happen off the main thread — see live().
    func applyLLM(_ llm: CoachingLLM) {
        coaching = CoachingService(db: db, prompts: prompts, llm: llm)
        coordinator.coaching = coaching
    }

    /// Opens the database and prompts and makes Debrief's folders private. Split from `live()`,
    /// which tests can't run, so they can check that a launch does all of it.
    nonisolated static func openStores(at loc: DataLocations.Resolved,
                                       supportRoot: URL) throws -> (db: AppDatabase, prompts: PromptStore) {
        let db = try AppDatabase.onDisk(at: loc.db.appendingPathComponent("debrief.sqlite"))
        let prompts = PromptStore(directory: loc.prompts)
        try prompts.ensureDefaults()
        // Every one of these is Debrief's own folder (a relocated one is a subfolder it
        // names inside the chosen parent). The export folder is the user's: never listed.
        DataLocations.restrictPermissions([supportRoot, loc.audio, loc.db, loc.prompts])
        return (db, prompts)
    }

    static func live() -> AppEnvironment {
        do {
            // MUST run before any store opens — it may move the DB directory.
            let loc = DataLocations.resolveAndReconcile()
            let (db, prompts) = try openStores(at: loc, supportRoot: RecordingStore.appSupportRoot())
            // Start with an empty-key client; the real LLM is resolved off-main below.
            // Coaching only runs long after launch (post-finalize), by which point the
            // real client has been swapped in.
            let coaching = CoachingService(db: db, prompts: prompts,
                                           llm: AnthropicClient(apiKey: "", model: resolveModel()))
            let keepAudio = UserDefaults.standard.bool(forKey: "keepAudioAfterTranscription")
            // Read once per launch, never swapped live: one interview's chunks must all go
            // through one model. Switching mid-call to a model that then can't be downloaded
            // would leave half a transcript that still finalizes as a success.
            let model = resolveTranscriptionModel()
            let transcriber = WhisperTranscriber(model: model)
            // A model the user just opted into isn't on disk yet: fetch and compile it now
            // (minutes) rather than in the middle of their next call. Failure is logged by the
            // transcriber and retried on first use. The default model only ever downloads on
            // first use, as the README's privacy section says.
            if model != .accurate { Task.detached { try? await transcriber.prepare() } }
            let coordinator = RecordingCoordinator(
                db: db, coaching: coaching,
                transcriber: transcriber,
                makeMicRecorder: { MicRecorder(writer: $0) },
                makeSystemRecorder: { SystemAudioRecorder(writer: $0) },
                recordingsRoot: loc.audio,
                deleteAudioOnSuccess: !keepAudio)
            // Constructing CallAlerts touches UNUserNotificationCenter, which traps when
            // run as an unbundled binary (`swift run`) — launch via the bundled
            // Debrief.app (scripts/make-app.sh) instead.
            let alerts = CallAlerts()
            let env = AppEnvironment(db: db, prompts: prompts, coaching: coaching,
                                     coordinator: coordinator, alerts: alerts,
                                     recordingsRoot: loc.audio)
            // Lets applicationShouldTerminate see in-flight finalize jobs; see AppDelegate.
            AppDelegate.environment = env
            alerts.onRecord = { [weak env] in
                guard let env else { return }
                Task { await env.startRecording() }
            }
            // Resolve the real coaching LLM (reads the API key) off the main thread, then
            // swap it in.
            Task.detached {
                let llm = resolveLLM()
                await MainActor.run { env.applyLLM(llm) }
            }
            return env
        } catch {
            fatalError("Debrief could not start: \(error)")
        }
    }

    /// All three run in `.common` rather than the default mode `Timer.scheduledTimer` would
    /// give them, so none of them stalls for the duration of a tracking gesture — a window
    /// resize, or a drag inside the popover's scroll view. That matters differently for each
    /// and for all of them: a call ending mid-drag should still be detected, stream health
    /// should still be checked, and a level meter should still be allowed to fall to zero
    /// instead of freezing at its last reading, which is the whole point of `meterTimer`.
    /// The meter tick also replaced a `Task.sleep` loop in the view, which was
    /// executor-driven and so mode-independent to begin with; `.common` is the faithful port.
    private func startTimers() {
        let detect = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            // Compute the snapshot off the main actor — micInUseByOtherProcess enumerates
            // every CoreAudio process object, too heavy to run on the UI thread every 3s.
            // Only pollDetection (which touches the coordinator) needs the main actor.
            Task { let snapshot = DetectionProbes.snapshot(); await self?.pollDetection(snapshot, at: Date()) }
        }
        detect.tolerance = 0.3   // on all three: lets macOS batch the wakeup with others
        RunLoop.main.add(detect, forMode: .common)
        detectTimer = detect
        let health = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.coordinator.checkStreamHealth(now: Date()) }
        }
        health.tolerance = 1
        RunLoop.main.add(health, forMode: .common)
        healthTimer = health
        // A process tap delivers nothing while the output device is idle, so a level meter
        // is only ever pushed *up* — nothing arrives to bring it back down, and the bar
        // latches at its last reading claiming audio that stopped. This is the one owner of
        // that correction, for the popover (idle and recording) and the main window's
        // recording bar (recording only, which is the only phase it draws meters in).
        // Neither view can do it for itself, because the failure is precisely the absence of
        // the callbacks that would make a view redraw. It mutates only when a bar actually
        // needs to drop, so an idle app publishes nothing.
        //
        // ponytail: unconditional 1s wakeup for the life of the process, chosen over
        // starting and stopping it around monitoring and recording, which would mean four
        // more lifecycle edges in the class CLAUDE.md flags as the concurrency-critical one.
        // It publishes nothing unless a bar actually has to drop, and it is far cheaper than
        // the 3s detect timer beside it, which enumerates every CoreAudio process object.
        let meter = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.coordinator.expireStaleLevels() }
        }
        meter.tolerance = 0.1
        RunLoop.main.add(meter, forMode: .common)
        meterTimer = meter
    }

    /// Polls in every phase: the mic probe excludes our own capture, so detection
    /// stays meaningful while recording — that's what lets a call ending end the
    /// recording. Internal + parameterized so tests can inject snapshots/clock.
    func pollDetection(_ snapshot: DetectionSnapshot, at now: Date) async {
        guard let event = detector.ingest(snapshot, at: now) else { return }
        switch event {
        case .callLikelyStarted:
            callDetected = true
            // Keyed on recording state alone: an earlier session still finalizing no longer
            // suppresses this alert, which closes the documented gap where a call starting
            // during finalize was never offered (the detector is already inCall by the time
            // finalize ends, so it never re-fired).
            if case .idle = coordinator.recordingPhase { alerts?.callDetected() }
        case .callLikelyEnded:
            callDetected = false
            alerts?.clear()
            if case .recording = coordinator.recordingPhase { await stopAndDebrief() }
        }
    }
}
