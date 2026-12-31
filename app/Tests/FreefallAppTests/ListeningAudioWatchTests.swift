import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

private struct MicFailure: Error {}

private final class FakeMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    var startError: Error?
    private(set) var starts = 0
    private(set) var stops = 0

    func start() throws {
        starts += 1
        if let startError { throw startError }
    }

    func stop() { stops += 1 }

    func emit(_ data: Data = Data([0, 0])) { onChunk?(data) }
}

@MainActor
private func watchState(_ mic: FakeMic) -> AppState {
    KeychainStore.service = "ai.freefall.listening-watch-tests"
    let suite = "ai.freefall.app.listening-watch-tests"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store, mic: mic)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .chatgpt
    s.agentAccounts = [.codex: .signedIn, .claude: .missing, .antigravity: .missing]
    s.speechModel = ""
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: true)))
    s.startAudioWatch = { _ in { } }  // no timer in tests: tests call the check directly
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    s.recordReadiness = { _ in }
    s.session = ClientSession(config: SessionConfig())
    s.status = .connected
    return s
}

// MARK: - Pure watchdog

@Test func watchWarnsOnceAfterNoAudioAndRecoversWhenAudioReturns() {
    var watch = MicrophoneAudioWatch(timeout: 2)
    watch.start(now: 10)
    let beforeTimeout = watch.check(now: 11.9)
    #expect(!beforeTimeout)
    let first = watch.check(now: 12)
    #expect(first)
    let repeatTick = watch.check(now: 15)
    #expect(!repeatTick, "one warning per stall, not one per tick")
    let recovered = watch.pcm(now: 16)
    #expect(recovered, "audio ends the warned stall")
    let again = watch.pcm(now: 16.1)
    #expect(!again, "normal audio after recovery is not another recovery")
    let early = watch.check(now: 17.9)
    #expect(!early)
    let nextStall = watch.check(now: 18.1)
    #expect(nextStall, "a new stall warns again once")
}

@Test func watchIgnoresAudioAfterStopAndTracksQuietPCMAsAudio() {
    var watch = MicrophoneAudioWatch(timeout: 2)
    watch.start(now: 0)
    let quiet = watch.pcm(now: 1)
    #expect(!quiet, "silent PCM still counts: it is a callback")
    let quietTick = watch.check(now: 2.9)
    #expect(!quietTick)
    let stalled = watch.check(now: 3.0)
    #expect(stalled)
    watch.stop()
    let stopped = watch.check(now: 10)
    #expect(!stopped)
    let late = watch.pcm(now: 10.1)
    #expect(!late, "late PCM after stop is ignored")
    watch.start(now: 20)
    let freshTick = watch.check(now: 21.9)
    #expect(!freshTick)
    let stalledAgain = watch.check(now: 22)
    #expect(stalledAgain)
}

// MARK: - Push to talk

@MainActor @Test func pushToTalkWarnsWhenNoPCMArrivesAndClearsOnRecovery() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }

    state.startListening()
    #expect(state.listening && mic.starts == 1)
    #expect(state.overlay.model.state == .listening)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    // Still stalled: no repeated warning.
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    // Silent PCM still counts and clears the warning back to Listening.
    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening)
    now += 1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .listening)

    state.stopListening()
    #expect(!state.listening && mic.stops == 1)
    #expect(state.overlay.model.state == .thinking)
}

@MainActor @Test func shortPressStopsWithoutWarningAndLateCallbackIsIgnored() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 10
    state.audioClock = { now }

    state.startListening()
    let oldChunk = mic.onChunk
    now += 1
    state.stopListening()
    #expect(state.overlay.model.state == .thinking)

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .thinking, "a stopped short press never warns")

    state.startListening()
    now += 0.5
    oldChunk?(Data([0, 0]))  // late callback from the earlier capture run
    now += 1.6  // 2.1 s since the new run started, with no new-run PCM
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    state.stopListening()
}

@MainActor @Test func failedMicStartDoesNotLeaveTheWatchRunning() {
    let mic = FakeMic()
    mic.startError = MicFailure()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }

    state.startListening()
    #expect(!state.listening)
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == "Microphone unavailable")

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == "Microphone unavailable")
}

// MARK: - Live

@MainActor @Test func liveWarnsRecoversAndWarnsAgainOnANewStall() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }

    state.setLive(true)
    #expect(state.live && mic.starts == 1)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening)

    // The stream stalls again after recovering: warn once more.
    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)

    state.endLive(notify: false)
    #expect(!state.live && mic.stops == 1)
    #expect(state.overlay.model.state == .idle)
    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .idle, "ended Live never warns")
}

@MainActor @Test func modeChangeThatEndsLiveStopsTheWatch() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    state.ensureBrain = { _, done in done(.failed("The brain could not start.")) }

    state.setLive(true)
    #expect(state.live && mic.starts == 1)

    state.mode = .guide  // closes the session and reconnects; the brain fails
    #expect(!state.live && mic.stops == 1)

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText != AppState.noAudioWarning)
}

// MARK: - A stall that goes on

/// The overlay's own 4 s error reset, run through its real code path.
@MainActor
private func runOverlayErrorReset(_ state: AppState) {
    state.overlay.model.advance(pointer: .zero, now: BuddyModel.now + 5)
}

@MainActor @Test func liveStaysWarnedThroughTheOverlayResetAndThenStops() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    runOverlayErrorReset(state)
    #expect(state.overlay.model.state == .idle)  // the reset ran
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error, "the warning stays while the stall goes on")
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    #expect(state.live && mic.stops == 0)

    now = 100 + AppState.micStopAfter - 0.1
    state.checkMicrophoneAudio()
    #expect(state.live, "not stopped before micStopAfter")

    now = 100 + AppState.micStopAfter
    state.checkMicrophoneAudio()
    #expect(!state.live && mic.stops == 1, "Live ends")
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.liveMicStopped)

    now += 30
    state.checkMicrophoneAudio()  // stopped: nothing more
    #expect(mic.stops == 1)
}

@MainActor @Test func pushToTalkStaysWarnedThroughTheOverlayResetAndThenStops() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 10
    state.audioClock = { now }
    state.startListening()

    now += 2.1
    state.checkMicrophoneAudio()
    runOverlayErrorReset(state)
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    now = 10 + AppState.micStopAfter
    state.checkMicrophoneAudio()
    #expect(!state.listening && mic.stops == 1, "push to talk stops listening")
    #expect(state.overlay.model.labelText == AppState.talkMicStopped)
}

@MainActor @Test func soundAfterTheOverlayResetShowsListeningAgain() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    runOverlayErrorReset(state)
    #expect(state.overlay.model.state == .idle)

    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening, "the mic is hearing again")
    now = 50 + AppState.micStopAfter + 1
    state.checkMicrophoneAudio()
    #expect(state.live, "sound came back: no stop")
    state.endLive(notify: false)
}

@MainActor @Test func talkDoesNotDismissAConfirmation() {
    let state = watchState(FakeMic())
    #expect(state.countdown == 10)
    state.overlay.model.requestConfirm(id: "close", summary: "Quit Calculator", countdown: 10)
    state.startListening()
    #expect(state.overlay.draws == 1)
    #expect(!state.listening)
    #expect(state.overlay.model.confirm?.id == "close")
    #expect(state.overlay.model.state == .waiting)
}

@MainActor @Test func theFirstWarningNeverAnswersAPendingConfirmation() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }
    state.setLive(true)
    var answers: [(String, Bool)] = []
    state.overlay.model.onConfirm = { answers.append(($0, $1)) }

    // The question is already up when the stall is first noticed.
    state.overlay.model.requestConfirm(id: "c1", summary: "Send the email", countdown: 30)
    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    #expect(answers.isEmpty, "the warning did not answer it")

    // Once the user answers (here: no) and the pill is free, the warning shows.
    state.overlay.model.answerConfirm(false)
    #expect(state.overlay.model.confirm == nil)
    state.overlay.model.set(state: .idle)
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    state.endLive(notify: false)
}

@MainActor @Test func aPendingConfirmationIsNeverOverriddenByTheMicState() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    state.overlay.model.requestConfirm(id: "c1", summary: "Send the email", countdown: 30)
    #expect(state.overlay.model.state == .waiting)

    now += 0.25
    state.checkMicrophoneAudio()  // the warning does not cover the question
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    mic.emit(Data(repeating: 0, count: 1920))  // nor does the recovery
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    state.endLive(notify: false)
}

@MainActor @Test func overlayReturnsToIdleAfterPushToTalkAndLive() throws {
    for live in [false, true] {
        let mic = FakeMic()
        let state = watchState(mic)
        if live { state.setLive(true) } else { state.startListening() }
        try #require(mic.starts == 1)
        let model = state.overlay.model
        model.setMicLevel(0.7)
        let start = BuddyModel.now
        model.advance(pointer: .zero, now: start)
        #expect(model.micLevel > 0 && model.wantsFastSteps)

        if live {
            state.endLive(notify: false)
        } else {
            state.stopListening()
            model.set(state: .idle)  // the reply has finished
        }
        for tick in 1...120 {
            model.advance(pointer: .zero, now: start + Double(tick) / 60)
        }
        #expect(model.micLevel == 0, "Live = \(live)")
        #expect(!model.wantsFastSteps, "Live = \(live)")
    }
}

// MARK: - Push-to-talk across connections

@MainActor @Test func talkingWhileConnectingKeepsTheConnectionAttemptAndTheMicClosed() {
    let mic = FakeMic()
    let state = watchState(mic)
    state.session = nil
    state.status = .off
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    var connects = 0
    state.ensureBrain = { _, _ in connects += 1 }

    state.startListening()
    state.stopListening()
    state.startListening()
    #expect(connects == 1)
    #expect(mic.starts == 0)
    #expect(!state.listening)
    #expect(state.status == .connecting)
    #expect(state.overlay.model.state != .listening)
    #expect(state.overlay.model.state == .error)  // "Connecting. Talk again when ready."
}

@MainActor @Test func aNewConnectionDiscardsTheUnfinishedTalk() {
    let state = watchState(FakeMic())
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    state.ensureBrain = { _, done in done(.failed("Test connection unavailable")) }
    state.startListening()
    #expect(state.listening)

    state.connect()
    state.stopListening()
    #expect(!state.listening)
    #expect(state.status == .unreachable("Test connection unavailable"))
    #expect(state.overlay.model.state != .thinking)
}

@MainActor @Test func aDroppedSessionCannotFinishAudioOnTheReplacement() throws {
    let mic = FakeMic()
    let state = watchState(mic)
    state.scheduleReconnect = { _, _ in }
    let first = try #require(state.session)
    let next = ClientSession(config: SessionConfig())
    state.wire(first)
    state.startListening()
    let oldCallback = try #require(mic.onChunk)
    mic.emit()
    #expect(first.connection.sentFrames == 1)

    first.events.disconnected("Test disconnect")
    #expect(!state.listening)
    state.session = next
    state.status = .connected
    state.wire(next)
    state.stopListening()
    #expect(next.connection.sentEvents == 0 && next.connection.sentFrames == 0)

    state.startListening()
    first.events.disconnected("Late notification")
    #expect(state.listening)
    oldCallback(Data([1, 0]))
    #expect(first.connection.sentFrames == 1 && next.connection.sentFrames == 0)
    mic.emit()
    state.stopListening()
    #expect(!state.listening && state.overlay.model.state == .thinking)
    #expect(next.connection.sentEvents == 1 && next.connection.sentFrames == 1)
}

@MainActor @Test func finishingFirstLookDiscardsTalkBeforeKeyUp() throws {
    let mic = FakeMic()
    let state = watchState(mic)
    let demo = try #require(state.session)
    state.firstLook = true
    state.firstLookState = .running
    state.startListening()
    #expect(state.listening && mic.starts == 1)
    let lateChunk = try #require(mic.onChunk)
    mic.emit()
    #expect(demo.connection.sentFrames == 1)

    state.demoProgress(TaskUpdated(taskID: "1", state: "done", title: "scroll down"))
    #expect(!state.firstLook && state.session == nil)
    #expect(!state.listening && mic.stops == 1)
    let frames = demo.connection.sentFrames
    lateChunk(Data([1, 0]))
    #expect(demo.connection.sentFrames == frames)

    state.stopListening()  // release Talk after the demo has closed
    #expect(mic.stops == 1)
    #expect(state.overlay.model.state != .thinking)
}

@MainActor @Test func changingModeDiscardsTalkBeforeClosingItsSession() {
    let state = watchState(FakeMic())
    #expect(state.mode != .guide)
    state.startListening()
    #expect(state.listening)
    state.mode = .guide
    #expect(!state.listening && state.session == nil)
    state.stopListening()
    #expect(state.overlay.model.state != .thinking)
}

// MARK: - Hands-free (synthetic PCM, no microphone, network or real speech service)

private final class OfflineSpeechStub: OnDeviceRecognizer {
    var supported = true
    var granted = true
    var result = "open Safari"
    var delayed = false
    private let lock = NSLock()
    private var waiting: CheckedContinuation<String, Never>?
    var pending: Bool { lock.withLock { waiting != nil } }
    func supportsOnDevice(_ locale: Locale) -> Bool { supported }
    func authorize() async -> Bool { granted }
    func transcribe(_ pcm: Data, locale: Locale) async throws -> String {
        if !delayed { return result }
        return await withCheckedContinuation { c in lock.withLock { waiting = c } }
    }
    func finish() {
        let reply = lock.withLock { defer { waiting = nil }; return waiting }
        reply?.resume(returning: result)
    }
}

@Suite(.serialized) @MainActor struct HandsFreeTests {
    private let mic = FakeMic()
    private let speech = OfflineSpeechStub()
    let sound = PCMChunker.littleEndian(Array(repeating: 2000, count: 960))
    let quiet = Data(count: 1920)

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try #require(ready())
    }

    private func started() async throws -> AppState {
        let state = watchState(mic)
        state.handsFreeSpeech = speech
        state.wire(try #require(state.session))
        #expect(!state.handsFreeRequested)
        state.setHandsFree(true)
        try await waitFor { state.handsFree }
        #expect(mic.starts == 1 && state.menuBarActivity.microphoneOpen)
        return state
    }

    private func phrase() {
        for _ in 0..<10 { mic.emit(sound) }
        for _ in 0..<20 { mic.emit(quiet) }
    }

    @Test func wholeRequestWithoutWakeWord() {
        for empty in ["", "   ", "\n", "…?!"] {
            #expect(HandsFreeRequest.command(empty) == nil)
        }
        #expect(HandsFreeRequest.command("  Open Notes. ") == "Open Notes.")
        #expect(HandsFreeRequest.command("scroll down") == "scroll down")
        #expect(HandsFreeRequest.command("42") == "42")
        #expect(HandsFreeRequest.command("Free fall is a physics term") == "Free fall is a physics term")
    }

    @Test func pauseAndLimits() {
        var detector = HandsFreeSegmenter()
        for _ in 0..<100 { #expect(detector.push(quiet) == nil) }
        for _ in 0..<2 { #expect(detector.push(sound) == nil) }
        for _ in 0..<25 { #expect(detector.push(quiet) == nil) }
        for _ in 0..<8 { #expect(detector.push(sound) == nil) }
        for _ in 0..<19 { #expect(detector.push(quiet) == nil) }
        guard case .utterance(let pcm) = detector.push(quiet) else {
            Issue.record("Expected a complete phrase")
            return
        }
        #expect(pcm.count == (6 + 8 + 20) * 1920)
        for _ in 0..<749 { #expect(detector.push(sound) == nil) }
        #expect(detector.push(sound) == .tooLong)
        for _ in 0..<50 { #expect(detector.push(sound) == nil) }
        for _ in 0..<30 { #expect(detector.push(quiet) == nil) }
    }

    @Test func staysOpenAcrossPlainRequestsUntilToggledOff() async throws {
        speech.delayed = true
        let state = try await started()
        var sent = [Envelope]()
        let connection = try #require(state.session?.connection)
        connection.sentTap = { sent.append($0) }
        state.startListening()
        #expect(!state.live && !state.listening && mic.starts == 1)
        for text in ["open Mail", "…", "open Notes", "scroll down"] {
            speech.result = text
            phrase()
            try await waitFor { speech.pending }
            speech.finish()
            try await waitFor { state.handsFreeNote == nil }
        }
        #expect(sent.compactMap { $0.data["text"]?.string } == ["open Mail", "open Notes", "scroll down"])
        #expect(sent.allSatisfy { $0.type == EventType.inputTextAppend && $0.data["spoken"]?.bool == true && $0.data["pointer"] != nil })
        #expect(connection.sentFrames == 0)
        #expect(state.handsFree && mic.starts == 1 && mic.stops == 0)
        state.setHandsFree(false)
        #expect(!state.handsFree && mic.stops == 1 && state.audioSeq == 0)
    }

    @Test func followUpDuringRecognitionKeepsItsFirstWords() async throws {
        speech.delayed = true
        let state = try await started()
        var sent = [String]()
        state.session?.connection.sentTap = { if let text = $0.data["text"]?.string { sent.append(text) } }
        phrase()
        try await waitFor { speech.pending }
        // Drive the next phrase on the main queue before allowing the first result.
        for _ in 0..<10 { state.hearHandsFree(sound) }
        for _ in 0..<20 { state.hearHandsFree(quiet) }
        speech.finish()
        try await waitFor { speech.pending && sent.count == 1 }
        speech.result = "scroll down"
        speech.finish()
        try await waitFor { sent.count == 2 }
        #expect(sent == ["open Safari", "scroll down"])
        #expect(mic.starts == 1 && mic.stops == 0)
        state.setHandsFree(false)
    }

    @Test func toggleOffDiscardsRecognitionAndBufferedSpeech() async throws {
        speech.delayed = true
        let state = try await started()
        var sent = false
        state.session?.connection.sentTap = { if $0.type == EventType.inputTextAppend { sent = true } }
        phrase()
        try await waitFor { speech.pending }
        for _ in 0..<10 { state.hearHandsFree(sound) }
        for _ in 0..<20 { state.hearHandsFree(quiet) }
        let oldCallback = mic.onChunk
        state.setHandsFree(false)
        state.setHandsFree(true)
        try await waitFor { state.handsFree }
        speech.finish()
        for _ in 0..<10 { oldCallback?(sound) }
        for _ in 0..<20 { oldCallback?(quiet) }
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(!sent && !speech.pending)
        #expect(state.handsFree && mic.starts == 2 && mic.stops == 1)
        state.setHandsFree(false)
    }

    @Test func pendingTranscriptsCannotCrossStopOrConfirmation() async throws {
        speech.delayed = true
        let state = try await started()
        var sent = false
        state.session?.connection.sentTap = { if $0.type == EventType.inputTextAppend { sent = true } }
        phrase()
        try await waitFor { speech.pending }
        state.session?.events.confirmationOpened()
        speech.finish()
        try await waitFor { state.handsFreeNote == nil }
        #expect(!sent)
        phrase()
        try await waitFor { speech.pending }
        state.session?.userStop()
        speech.finish()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(!sent && !state.handsFree && mic.stops == 1)
    }

    @Test func offWhileAskingAndDeniedSpeechLeaveMicClosed() async throws {
        let state = watchState(mic)
        state.handsFreeSpeech = speech
        state.setHandsFree(true)
        state.setHandsFree(false)
        await Task.yield()
        #expect(!state.handsFreeRequested && mic.starts == 0)
        speech.granted = false
        state.setHandsFree(true)
        try await waitFor { !state.handsFreeRequested }
        #expect(mic.starts == 0 && state.handsFreeNote != nil)
        speech.supported = false
        state.setHandsFree(true)
        #expect(mic.starts == 0 && !state.handsFreeRequested)
    }

    @Test func stalledMicClosesAndLateChunksCannotReopenIt() async throws {
        let state = try await started()
        let old = mic.onChunk
        state.audioClock = { .greatestFiniteMagnitude }
        state.checkMicrophoneAudio()
        old?(sound)
        await Task.yield()
        #expect(!state.handsFreeRequested && mic.stops == 1 && state.audioSeq == 0)
    }
}
