import XCTest
import AppKit
import Combine
@testable import DebriefApp
import CaptureKit
import Transcriber
import Store
import CoachingEngine

/// The level meters move ~10 times a second for a whole interview, and `AppEnvironment`
/// forwards every coordinator change to every view. While levels were published through the
/// coordinator, that redrew the entire app on each tick and was most of what a recording cost
/// in battery. Nothing looks wrong when this regresses, so it is pinned by counting.
@MainActor
final class LevelRedrawTests: XCTestCase {
    private func makeEnv(registry: RecorderRegistry) throws -> AppEnvironment {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let db = try AppDatabase.inMemory()
        let prompts = PromptStore(directory: root.appendingPathComponent("prompts"))
        try prompts.ensureDefaults()
        let coaching = CoachingService(db: db, prompts: prompts, llm: OKStubLLM())
        let coordinator = RecordingCoordinator(
            db: db, coaching: coaching,
            transcriber: FakeTranscriber(textForChunk: "final"),
            makeMicRecorder: { registry.make(writer: $0) },
            makeSystemRecorder: { registry.make(writer: $0) },
            recordingsRoot: root.appendingPathComponent("recordings"), chunkDuration: 1.0)
        return AppEnvironment(db: db, prompts: prompts, coaching: coaching, coordinator: coordinator,
                              recordingsRoot: root.appendingPathComponent("recordings"))
    }

    private func waitUntil(_ description: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), description)
    }

    /// Drives both streams through a burst in which every tick is far enough apart to reach
    /// the meters, and asserts that only the meters noticed.
    private func assertTicksReachOnlyTheMeters(_ env: AppEnvironment, _ streams: [RecorderRegistry.Spy],
                                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let coordinator = env.coordinator
        var fromCoordinator = 0, fromEnvironment = 0, fromMeters = 0
        let subscriptions = [
            coordinator.objectWillChange.sink { _ in fromCoordinator += 1 },
            env.objectWillChange.sink { _ in fromEnvironment += 1 },
            coordinator.micMeter.objectWillChange.sink { _ in fromMeters += 1 },
            coordinator.systemMeter.objectWillChange.sink { _ in fromMeters += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        for tick in 1...6 {
            let level = Float(tick) / 10
            streams[0].onLevel?(level)
            streams[1].onLevel?(level)
            try await waitUntil("tick \(tick) reached both meters") {
                coordinator.micLevel == level && coordinator.systemLevel == level
            }
            try await Task.sleep(nanoseconds: 110_000_000)   // past the 10Hz display throttle
        }
        // The two timers that read the same state must be as quiet when nothing is wrong.
        coordinator.checkStreamHealth(now: Date())
        coordinator.expireStaleLevels(now: Date().addingTimeInterval(5))
        XCTAssertEqual(coordinator.systemLevel, 0, "precondition: the expiry ran", file: file, line: line)

        XCTAssertEqual(fromMeters, 13, "6 ticks on each meter and one expiry", file: file, line: line)
        XCTAssertEqual(fromCoordinator, 0, "a level tick published from the coordinator", file: file, line: line)
        XCTAssertEqual(fromEnvironment, 0, "a level tick redrew the whole app", file: file, line: line)
    }

    func testLevelTicksWhileRecordingPublishNothingAppWide() async throws {
        let registry = RecorderRegistry()
        let env = try makeEnv(registry: registry)
        await env.coordinator.startRecording()
        try await assertTicksReachOnlyTheMeters(env, registry.all)
    }

    func testLevelTicksWhileMonitoringPublishNothingAppWide() async throws {
        let registry = RecorderRegistry()
        let env = try makeEnv(registry: registry)
        await env.coordinator.startMonitoring()
        try await assertTicksReachOnlyTheMeters(env, registry.all)
    }

    /// The live loop reports progress every 5s whether or not a chunk has closed since.
    func testALivePassThatChangedNothingPublishesNothing() async throws {
        let env = try makeEnv(registry: RecorderRegistry())
        await env.coordinator.startRecording()
        await env.coordinator.transcribeNewChunks()
        XCTAssertNotNil(env.coordinator.transcribeProgress, "precondition: the pass reported progress")

        var published = 0
        let subscription = env.objectWillChange.sink { _ in published += 1 }
        defer { subscription.cancel() }
        await env.coordinator.transcribeNewChunks()
        XCTAssertEqual(published, 0, "an idle pass redrew the whole app")
    }

    /// The display drops most readings; the 60s "No audio" check must not. Here the only
    /// audible reading lands inside the throttle window of a silent one, so it never reaches
    /// the meter — and it still has to count as audio that arrived.
    func testAReadingTheMeterSkipsStillCountsAsAudio() async throws {
        let registry = RecorderRegistry()
        let coordinator = try makeEnv(registry: registry).coordinator
        await coordinator.startRecording()
        let started = Date()

        try await Task.sleep(nanoseconds: 500_000_000)
        for stream in registry.all {
            stream.onLevel?(0.0001)
            stream.onLevel?(0.5)
        }
        try await waitUntil("the silent readings landed") {
            coordinator.micLevel == 0.0001 && coordinator.systemLevel == 0.0001
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(coordinator.micLevel, 0.0001, "precondition: the audible reading was throttled")
        XCTAssertEqual(coordinator.systemLevel, 0.0001, "precondition: the audible reading was throttled")

        // Over 60s since the recording started, under 60s since the audible readings.
        coordinator.checkStreamHealth(now: started.addingTimeInterval(60.25))
        XCTAssertNil(coordinator.streamWarning, "audio the meter skipped was reported as silence")
    }

    /// The meters outlive the session that was feeding them, so stopping has to zero them.
    func testStoppingARecordingZeroesTheMeters() async throws {
        let registry = RecorderRegistry()
        let coordinator = try makeEnv(registry: registry).coordinator
        await coordinator.startRecording()
        let streams = registry.all
        streams[0].onLevel?(0.6)
        streams[1].onLevel?(0.4)
        try await waitUntil("levels landed") { coordinator.micLevel == 0.6 && coordinator.systemLevel == 0.4 }

        _ = await coordinator.stopAndFinalize(metadata: .init(company: "Acme", roundType: .behavioral, notes: ""))
        XCTAssertEqual(coordinator.micLevel, 0)
        XCTAssertEqual(coordinator.systemLevel, 0)

        // A buffer that was still in flight when the recorders stopped.
        try await Task.sleep(nanoseconds: 110_000_000)
        streams[0].onLevel?(0.9)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coordinator.micLevel, 0, "an ended session moved a meter nothing is feeding")
        await coordinator.awaitAllFinalizes()
    }

    /// The pickers read a cached list. A type made in Settings refreshes it, and a file dropped
    /// into the prompts folder by hand is there by the time the next recording offers it.
    func testNewRoundTypesAppearWithoutARelaunch() async throws {
        let env = try makeEnv(registry: RecorderRegistry())
        XCTAssertEqual(env.roundTypes, env.prompts.availableRoundTypes(), "the list must be loaded at launch")

        let made = RoundType(rawValue: "made_in_settings")
        try env.prompts.write("# Overlay", for: made)
        env.refreshRoundTypes()   // what Settings → Interview types does after every save and delete
        XCTAssertTrue(env.roundTypes.contains(made))

        let dropped = RoundType(rawValue: "dropped_in_folder")
        try env.prompts.write("# Overlay", for: dropped)
        await env.startRecording()
        XCTAssertTrue(env.roundTypes.contains(dropped))

        // Mid-recording the picker is already on screen, so coming back from Finder is the cue.
        let addedLater = RoundType(rawValue: "added_mid_recording")
        try env.prompts.write("# Overlay", for: addedLater)
        try env.prompts.delete(dropped)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(env.roundTypes.contains(addedLater))
        XCTAssertFalse(env.roundTypes.contains(dropped), "a deleted type stayed selectable")

        // An unchanged list must not publish: surfaces refresh it as they appear.
        var published = 0
        let subscription = env.$roundTypes.dropFirst().sink { _ in published += 1 }
        defer { subscription.cancel() }
        env.refreshRoundTypes()
        XCTAssertEqual(published, 0)
    }
}
