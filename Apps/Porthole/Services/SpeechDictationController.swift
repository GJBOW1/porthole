import AVFoundation
import Foundation
import Observation
import Speech
import UIKit

/// Voice-to-text for the mic key, in the style of Wispr Flow: no "Done" tap needed.
///
/// - **Hold** the mic key to talk, release to stop; the final text is typed on the Mac automatically.
/// - **Tap** the mic key for hands-free; it commits after ~1.5 s of silence.
/// - Partial results stream into `liveTranscript` while you speak.
/// - With "Use Wispr Flow on Mac" on, holding the key holds Wispr's push-to-talk hotkey on the Mac instead
///   (the Mac's mic and Wispr do the transcription); a tap toggles the hold for hands-free.
///
/// Concurrency: this class is `@MainActor`. Every callback that Apple delivers on another queue
/// (permission prompts, the audio tap, the recognizer) is built in a `nonisolated` helper so it is never
/// main-actor isolated; they copy out plain values and hop back with `Task { @MainActor … }`.
@MainActor
@Observable
public final class SpeechDictationController {
    public enum Mode: Equatable, Sendable {
        case idle
        case handsFree
        case pushToTalk
    }

    public private(set) var mode: Mode = .idle
    public private(set) var liveTranscript: String = ""
    public private(set) var statusMessage: String?
    /// True when the user must flip Speech Recognition or Microphone on in Settings.
    public private(set) var needsOpenSettings: Bool = false
    /// True while the Mac's Wispr Flow (not the phone mic) is doing the listening.
    public private(set) var isUsingWisprOnMac: Bool = false
    /// True between "stop talking" and the final text being sent (the recognizer's last words).
    public private(set) var isFinishing: Bool = false

    /// Sends the finished text to the Mac.
    public var onCommittedText: ((String) -> Void)?
    /// Presses (`true`) or releases (`false`) Wispr Flow's push-to-talk hotkey on the Mac.
    public var onWisprHold: ((Bool) -> Void)?
    /// False for sessions that can't reach a real Mac (Practice); the phone mic is used instead.
    public var allowsWisprOnMac = true
    /// Set once Wispr can't hear the user this session (host said no, or "iPhone Mic" was tapped).
    public private(set) var usesPhoneMicThisSession = false
    /// A short note shown while dictating, e.g. why the phone mic took over.
    public private(set) var routeNote: String?

    /// Seconds of silence in hands-free before the text is committed.
    nonisolated static let silenceCommitSeconds: Double = 1.5
    /// If nothing is heard at all in hands-free, give up after this long.
    nonisolated static let noSpeechTimeoutSeconds: Double = 8
    /// After release, wait at most this long for the recognizer's final result.
    nonisolated static let finalResultGraceSeconds: Double = 1.2

    private let recognizer = SFSpeechRecognizer(locale: .current)
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTask: Task<Void, Never>?
    private var finalizeTask: Task<Void, Never>?
    private var isStarting = false
    private var stopRequestedDuringStart = false
    /// Bumped for every recognition session so late callbacks from a cancelled one are ignored.
    private var generation = 0
    /// Text from earlier recognizer segments of this same dictation (it can end a segment on a pause).
    private var carriedText = ""
    private var restartsLeft = 0
    /// When the mic actually started listening; a very short press is treated as a tap.
    private var listenStartedAt: Date?
    /// Finger lifted before listening began (e.g. during the permission prompt): start hands-free instead.
    nonisolated static let shortPressSeconds: Double = 1.0
    nonisolated static let maxSegmentRestarts = 3

    public init() {}

    public var isRecording: Bool {
        mode != .idle
    }

    /// Text for the banner while dictating.
    public var bannerText: String {
        if let statusMessage { return statusMessage }
        if isUsingWisprOnMac { return routeNote ?? "Wispr Flow is listening on your Mac…" }
        if let routeNote, liveTranscript.isEmpty, carriedText.isEmpty { return routeNote }
        if isFinishing { return "Finishing…" }
        let heard = Self.joined(carriedText, liveTranscript)
        return heard.isEmpty ? "Listening on device…" : heard
    }

    // MARK: - User actions

    /// Quick tap on the mic key.
    public func toggleHandsFree() {
        if mode != .idle {
            finish()
        } else if !isStarting {
            start(.handsFree)
        }
    }

    /// Finger down and held on the mic key.
    public func beginPushToTalk() {
        guard mode == .idle, !isStarting else { return }
        start(.pushToTalk)
    }

    /// Finger lifted after holding the mic key.
    public func endPushToTalk() {
        if isStarting { stopRequestedDuringStart = true; return }
        guard mode == .pushToTalk else { return }
        // A short press with nothing said is really a tap: keep listening hands-free
        // instead of ending in "Didn't catch that". (Wispr: keep holding until the next tap.)
        if !isFinishing, liveTranscript.isEmpty, carriedText.isEmpty,
           let started = listenStartedAt, Date().timeIntervalSince(started) < Self.shortPressSeconds {
            mode = .handsFree
            if !isUsingWisprOnMac { scheduleSilenceCommit(after: Self.noSpeechTimeoutSeconds) }
            return
        }
        finish()
    }

    /// Abandons dictation without sending anything (session ended, Dismiss tapped, …).
    public func cancel() {
        releaseWisprHoldIfNeeded()
        cancelTimers()
        teardownRecognition()
        liveTranscript = ""
        carriedText = ""
        routeNote = nil
        statusMessage = nil
        needsOpenSettings = false
        isFinishing = false
        isUsingWisprOnMac = false
        isStarting = false
        stopRequestedDuringStart = false
        mode = .idle
    }

    /// Stops listening and sends what was heard. Safe to call from the banner's "Done".
    public func stopAndCommit() {
        finish()
    }

    // MARK: - Start

    /// Wispr Flow on the Mac is the default (see `ClientPreferences.useWisprFlowOnMac`).
    private var wantsWisprOnMac: Bool {
        guard allowsWisprOnMac, !usesPhoneMicThisSession else { return false }
        let d = UserDefaults.standard
        return d.object(forKey: "client.useWisprFlowOnMac") == nil || d.bool(forKey: "client.useWisprFlowOnMac")
    }

    /// True when the mic key would go to Wispr on the Mac right now (for the banner's switch).
    public var canSwitchBackToWispr: Bool {
        usesPhoneMicThisSession && allowsWisprOnMac
    }

    // MARK: - Wispr route feedback from the Mac

    /// The Mac is opening Wispr Flow (it wasn't running).
    public func wisprIsLaunching() {
        guard isUsingWisprOnMac else { return }
        routeNote = "Opening Wispr Flow on your Mac…"
    }

    /// Wispr is running and the hotkey is held.
    public func wisprIsReady() {
        guard isUsingWisprOnMac else { return }
        routeNote = nil
    }

    /// The Mac can't use Wispr. Fall back to the iPhone mic for the rest of this session,
    /// continuing the current press (hold stays hold, hands-free stays hands-free).
    public func wisprIsUnavailable(reason: String) {
        usesPhoneMicThisSession = true
        guard isUsingWisprOnMac, mode != .idle else {
            statusMessage = "\(reason) Using iPhone mic."
            return
        }
        let target = mode
        isUsingWisprOnMac = false   // the Mac already isn't holding anything
        mode = .idle
        start(target)
        routeNote = "\(reason) Using iPhone mic."
    }

    /// Banner switch: stop Wispr on the Mac and listen with the iPhone mic instead
    /// (for when you're away from the Mac and its mic can't hear you).
    public func switchToPhoneMic() {
        usesPhoneMicThisSession = true
        if isUsingWisprOnMac, mode != .idle {
            releaseWisprHoldIfNeeded()
            isUsingWisprOnMac = false
            mode = .idle
            start(.handsFree)
            routeNote = "Using iPhone mic."
        }
    }

    /// Banner switch back to Wispr Flow on the Mac for the next press.
    public func switchBackToWispr() {
        cancel()
        usesPhoneMicThisSession = false
    }

    private var hapticsEnabled: Bool {
        UserDefaults.standard.object(forKey: "client.hapticsEnabled") == nil
            || UserDefaults.standard.bool(forKey: "client.hapticsEnabled")
    }

    private func start(_ target: Mode) {
        statusMessage = nil
        needsOpenSettings = false
        routeNote = nil
        if wantsWisprOnMac {
            startWisprHold(target)
        } else {
            isStarting = true
            stopRequestedDuringStart = false
            Task { await requestPermissionsAndStart(targetMode: target) }
        }
    }

    private func startWisprHold(_ target: Mode) {
        guard onWisprHold != nil else {
            statusMessage = "Not connected to a Mac."
            return
        }
        isUsingWisprOnMac = true
        mode = target
        listenStartedAt = Date()
        onWisprHold?(true)
        playHaptic(.start)
    }

    private func requestPermissionsAndStart(targetMode: Mode) async {
        defer { isStarting = false }

        guard let recognizer, recognizer.isAvailable else {
            statusMessage = "Speech recognition isn't available right now."
            return
        }

        // Strictly on-device recognition (SPEC §2.2).
        guard recognizer.supportsOnDeviceRecognition else {
            statusMessage = "On-device dictation isn't available on this device."
            return
        }

        let speechAuth = await Self.requestSpeechAuthorization()
        guard speechAuth == .authorized else {
            statusMessage = "Allow Speech Recognition in Settings to dictate."
            needsOpenSettings = (speechAuth == .denied)
            return
        }

        let micAllowed = await Self.requestMicrophonePermission()
        guard micAllowed else {
            statusMessage = "Allow Microphone access in Settings to dictate."
            needsOpenSettings = true
            return
        }

        // The finger may already have lifted while the permission prompts were up:
        // treat that like a tap and listen hands-free.
        var targetMode = targetMode
        if stopRequestedDuringStart {
            stopRequestedDuringStart = false
            targetMode = .handsFree
        }

        do {
            carriedText = ""
            restartsLeft = Self.maxSegmentRestarts
            try startAudioAndRecognition(with: recognizer, targetMode: targetMode)
            playHaptic(.start)
            if targetMode == .handsFree { scheduleSilenceCommit(after: Self.noSpeechTimeoutSeconds) }
        } catch {
            statusMessage = "Could not start dictation."
            teardownRecognition()
            mode = .idle
        }
    }

    private func startAudioAndRecognition(with recognizer: SFSpeechRecognizer, targetMode: Mode) throws {
        teardownRecognition()

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        // inputNode.outputFormat can be 0 Hz / 0 channels if queried too early;
        // installTap with that format aborts. Use a valid hardware-backed format.
        var recordingFormat = inputNode.outputFormat(forBus: 0)
        if recordingFormat.sampleRate < 1 || recordingFormat.channelCount < 1 {
            let rate = audioSession.sampleRate > 0 ? audioSession.sampleRate : 48_000
            guard let fallback = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
                throw DictationStartError.invalidInputFormat
            }
            recordingFormat = fallback
        }
        if recordingFormat.sampleRate < 1 || recordingFormat.channelCount < 1 {
            throw DictationStartError.invalidInputFormat
        }
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: recordingFormat,
            block: Self.makeTapHandler(request: request)
        )

        engine.prepare()
        try engine.start()

        self.audioEngine = engine
        self.recognitionRequest = request
        self.liveTranscript = ""
        self.isFinishing = false
        self.mode = targetMode
        self.listenStartedAt = Date()

        generation += 1
        self.recognitionTask = recognizer.recognitionTask(
            with: request,
            resultHandler: Self.makeResultHandler(owner: self, generation: generation)
        )
    }

    // MARK: - Finish

    /// Ends a dictation: Wispr → release the hotkey; phone mic → stop capture, then send the final text.

    private func finish() {
        guard mode != .idle, !isFinishing else { return }

        if isUsingWisprOnMac {
            releaseWisprHoldIfNeeded()
            isUsingWisprOnMac = false
            mode = .idle
            playHaptic(.stop)
            return
        }

        // Stop capturing, but keep the recognizer alive for its last words.
        cancelSilenceTimer()
        isFinishing = true
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        finalizeTask?.cancel()
        finalizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.finalResultGraceSeconds))
            guard !Task.isCancelled else { return }
            self?.commit()
        }
    }

    /// Sends the cleaned transcript to the Mac and returns to idle.
    private func commit() {
        guard mode != .idle else { return }
        let text = Self.cleanedTranscript(Self.joined(carriedText, liveTranscript))
        cancelTimers()
        teardownRecognition()
        liveTranscript = ""
        carriedText = ""
        isFinishing = false
        mode = .idle
        if text.isEmpty {
            statusMessage = "Didn't catch that. Try again."
        } else {
            onCommittedText?(text)
            playHaptic(.stop)
        }
    }

    /// Applies one recognizer callback on the main actor.
    private func handleRecognition(generation gen: Int, transcript: String?, isFinal: Bool, hasError: Bool) {
        guard gen == generation, mode != .idle else { return }
        if let transcript, !transcript.isEmpty {
            liveTranscript = transcript
            if mode == .handsFree, !isFinishing {
                scheduleSilenceCommit(after: Self.silenceCommitSeconds)
            }
        }
        if isFinal || hasError {
            // The recognizer can end a segment on its own (a pause, a hiccup) while the user is
            // still talking or holding the key. Carry what we have and keep listening.
            let stillActive = !isFinishing && restartsLeft > 0 && !isUsingWisprOnMac
            let hasText = !liveTranscript.isEmpty
            if stillActive, (mode == .pushToTalk && (hasText || hasError)) || (hasError && !hasText) {
                restartsLeft -= 1
                carriedText = Self.joined(carriedText, liveTranscript)
                if let recognizer, (try? startAudioAndRecognition(with: recognizer, targetMode: mode)) != nil {
                    return
                }
            }
            commit()
        }
    }

    private func scheduleSilenceCommit(after seconds: Double) {
        silenceTask?.cancel()
        silenceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    // MARK: - Helpers

    nonisolated static func joined(_ a: String, _ b: String) -> String {
        let x = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let y = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if x.isEmpty { return y }
        if y.isEmpty { return x }
        return x + " " + y
    }

    /// Light cleanup: trim, then capitalize the first letter.
    nonisolated static func cleanedTranscript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return first.uppercased() + trimmed.dropFirst()
    }

    private enum HapticKind { case start, stop }

    private func playHaptic(_ kind: HapticKind) {
        guard hapticsEnabled else { return }
        switch kind {
        case .start: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .stop: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func releaseWisprHoldIfNeeded() {
        if isUsingWisprOnMac { onWisprHold?(false) }
    }

    private func cancelSilenceTimer() {
        silenceTask?.cancel()
        silenceTask = nil
    }

    private func cancelTimers() {
        cancelSilenceTimer()
        finalizeTask?.cancel()
        finalizeTask = nil
    }

    private func teardownRecognition() {
        generation += 1   // anything still in flight from the old session is stale
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Callbacks that cross an isolation boundary
    //
    // Everything below is created in a `nonisolated` context on purpose. A closure
    // written inside a `@MainActor` method inherits main-actor isolation, and Swift 6
    // then asserts the main queue when the closure runs. The audio tap fires on
    // `RealtimeMessenger.mServiceQueue` and the recognizer on its own queue, so
    // those closures must not be main-actor isolated (crash reports 094705 / 094712:
    // `closure #1 in SpeechDictationController.startAudioAndRecognition` ->
    // `_swift_task_checkIsolatedSwift` -> `_dispatch_assert_queue_fail`).

    /// Audio tap: runs on a realtime audio queue. Only touches the request, which
    /// `SFSpeechAudioBufferRecognitionRequest.append(_:)` allows from any thread.
    nonisolated private static func makeTapHandler(
        request: SFSpeechAudioBufferRecognitionRequest
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        let box = UncheckedSendableBox(request)
        return { buffer, _ in
            box.value.append(buffer)
        }
    }

    /// Recognizer result: runs off the main actor, copies out plain values, then hops.
    nonisolated private static func makeResultHandler(
        owner: SpeechDictationController,
        generation: Int
    ) -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        return { [weak owner] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = (error != nil)
            Task { @MainActor in
                owner?.handleRecognition(generation: generation, transcript: transcript, isFinal: isFinal, hasError: hasError)
            }
        }
    }

    /// SpeechKit delivers this callback off the main actor; keep the helper
    /// `nonisolated` so the resume is legal under Swift 6.
    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    nonisolated private static func requestMicrophonePermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

/// Carries a reference that Apple documents as safe to use from any thread.
private final class UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private enum DictationStartError: Error {
    case invalidInputFormat
}
