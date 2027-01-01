import AVFoundation
import Speech
import SwiftUI
import os

// All audio lifecycle operations run on one queue, even across rapid cancel/restart.
// Only the tap accesses requests concurrently, through AudioInput's lock.
private nonisolated final class SpeechBridge: @unchecked Sendable {
    enum Event: Sendable {
        case recording
        case transcript(String, final: Bool)
        case failed(String)
    }

    private final class AudioInput: @unchecked Sendable {
        private struct State {
            var primary: SFSpeechAudioBufferRecognitionRequest?
            var fallback: SFSpeechAudioBufferRecognitionRequest?
        }
        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        func begin(_ request: SFSpeechAudioBufferRecognitionRequest) {
            state.withLockUnchecked { input in
                input.primary = request
                // Buffer the opening audio for a single retry, without starting a second task.
                if request.requiresOnDeviceRecognition {
                    input.fallback = SFSpeechAudioBufferRecognitionRequest()
                }
            }
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            state.withLockUnchecked { input in
                input.primary?.append(buffer)
                input.fallback?.append(buffer)
            }
        }

        func discardFallback() {
            state.withLockUnchecked { $0.fallback = nil }
        }

        func retry() -> SFSpeechAudioBufferRecognitionRequest? {
            state.withLockUnchecked { input in
                guard let retry = input.fallback else { return nil }
                input.primary = retry
                input.fallback = nil
                return retry
            }
        }

        func end() -> SFSpeechAudioBufferRecognitionRequest? {
            let requests = state.withLockUnchecked { input in
                defer { input = State() }
                return input
            }
            requests.primary?.endAudio()
            requests.fallback?.endAudio()
            return requests.fallback
        }
    }

    private static let queue = DispatchQueue(label: "DotChat.speech", qos: .userInitiated)
    private let input = AudioInput()
    private let audio = AVAudioSession.sharedInstance()
    private var active = false
    private var observers: [NSObjectProtocol] = []
    private var engine: AVAudioEngine?
    private var recorder: AVAudioRecorder?
    private var capture: URL?
    private var finishedFallback: SFSpeechAudioBufferRecognitionRequest?
    private var speech: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var attempt = 0
    private var hasText = false
    private var closed = false
    private let events: AsyncStream<Event>.Continuation

    init(_ events: AsyncStream<Event>.Continuation) {
        self.events = events
    }

    nonisolated static func authorized() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission(), !Task.isCancelled else { return false }
        return await withCheckedContinuation { continuation in
            let once = OSAllocatedUnfairLock(initialState: false)
            SFSpeechRecognizer.requestAuthorization { status in
                let first = once.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: status == .authorized) }
            }
        }
    }

    func start() {
        Self.queue.async { [self] in
            guard !closed else { return }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer(),
                  recognizer.isAvailable else {
                fail("语音识别暂不可用，请稍后重试。")
                return
            }
            speech = recognizer
            do {
                try audio.setCategory(.record, mode: .measurement)
                try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
                try audio.setActive(true)
                active = true
                observeAudio()
                do { try startEngine(recognizer) }
                catch { try startRecorder() }
                events.yield(.recording)
            } catch {
                fail("无法开始录音，请检查麦克风是否可用。")
            }
        }
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: audio, queue: nil) { [weak self] notification in
            guard let reason = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  reason == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.interrupt("录音已中断，请重新听写。")
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: audio, queue: nil) { [weak self] notification in
            guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            switch AVAudioSession.RouteChangeReason(rawValue: reason) {
            case .newDeviceAvailable, .oldDeviceUnavailable, .noSuitableRouteForCategory, .routeConfigurationChange, .override:
                self?.interrupt("音频设备已切换，请重新听写。")
            default: break
            }
        })
    }

    private func interrupt(_ message: String) {
        Self.queue.async { [weak self] in
            guard let self, self.active else { return }
            self.fail(message)
        }
    }

    private func startEngine(_ recognizer: SFSpeechRecognizer) throws {
        guard audio.isInputAvailable else { throw APIError("麦克风不可用") }
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw APIError("无效的录音格式") }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        input.begin(request)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [input] buffer, _ in
            input.append(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            _ = input.end()
            throw error
        }
        self.engine = engine
        recognize(request)
        Self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.input.discardFallback()
        }
    }

    private func startRecorder() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        capture = url
        let mic = try AVAudioRecorder(url: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ])
        guard mic.record() else { throw APIError("录音没有启动") }
        recorder = mic
    }

    private func recognize(_ request: SFSpeechRecognitionRequest) {
        guard let speech else { return }
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let local = request.requiresOnDeviceRecognition
        attempt += 1
        let current = attempt
        task = speech.recognitionTask(with: request) { [weak self] result, error in
            // Extract values on Speech's callback queue. Never transfer framework objects.
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let final = result?.isFinal == true
            let failed = error != nil
            Self.queue.async { [weak self] in
                guard let self, !self.closed, self.attempt == current else { return }
                if !text.isEmpty {
                    self.hasText = true
                    self.input.discardFallback()
                }
                if final || failed {
                    if !self.hasText && local && self.retryOnline() { return }
                    if failed && !final && self.active && self.hasText {
                        self.fail("语音识别已中断，已保留听写内容。")
                        return
                    }
                    guard self.hasText else {
                        self.fail("没有识别出文字，请重试或使用键盘听写。")
                        return
                    }
                    self.events.yield(.transcript(text, final: true))
                    self.close()
                } else if !text.isEmpty {
                    self.events.yield(.transcript(text, final: false))
                }
            }
        }
    }

    private func retryOnline() -> Bool {
        let retry: SFSpeechRecognitionRequest
        if let capture { retry = SFSpeechURLRecognitionRequest(url: capture) }
        else if let finishedFallback {
            retry = finishedFallback
            self.finishedFallback = nil
        } else if let buffered = input.retry() { retry = buffered }
        else { return false }
        task?.cancel()
        retry.requiresOnDeviceRecognition = false
        recognize(retry)
        return true
    }

    func finish() {
        Self.queue.async { [self] in
            guard active, !closed else { return }
            stopAudio()
            if let capture {
                let request = SFSpeechURLRecognitionRequest(url: capture)
                request.requiresOnDeviceRecognition = speech?.supportsOnDeviceRecognition == true
                recognize(request)
            }
        }
    }

    private func stopAudio() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
            finishedFallback = input.end()
        }
        recorder?.stop()
        recorder = nil
        if active {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
    }

    func cancel() {
        Self.queue.async { [self] in close() }
    }

    private func fail(_ message: String) {
        events.yield(.failed(message))
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        stopAudio()
        task?.cancel()
        task = nil
        speech = nil
        finishedFallback = nil
        if let capture { try? FileManager.default.removeItem(at: capture) }
        capture = nil
        events.finish()
    }
}

@MainActor protocol DictationDraft: AnyObject {
    var dictationID: String { get }
    var draft: String { get set }
    var error: String? { get set }
}

extension Store: DictationDraft {
    var dictationID: String { current.id }
}

@MainActor @Observable final class Dictation {
    enum Phase { case idle, permission, recording, transcribing }
    enum Feedback { case started, stopped, success, error, cancelled }
    private(set) var phase: Phase = .idle
    private(set) var feedback: Feedback?
    @ObservationIgnored private var bridge: SpeechBridge?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var pacer: Task<Void, Never>?
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var baseDraft = ""
    @ObservationIgnored private var visible = ""
    @ObservationIgnored private var target = ""
    @ObservationIgnored private var pending: Substring = ""
    @ObservationIgnored private var final = false
    @ObservationIgnored var reduced = false

    private var displayedDraft: String {
        guard !visible.isEmpty else { return baseDraft }
        let separator = baseDraft.last?.isWhitespace == false ? " " : ""
        return baseDraft + separator + visible
    }

    func begin(_ store: any DictationDraft, reduced: Bool) {
        guard phase == .idle else { return }
        self.reduced = reduced
        baseDraft = store.draft
        owner = store.dictationID
        phase = .permission
        feedback = nil
        listener = Task {
            let granted = await SpeechBridge.authorized()
            guard !Task.isCancelled, ownsDraft(store) else { return }
            guard granted else {
                fail(store, "请在系统设置中允许使用麦克风和语音识别。")
                return
            }
            let (events, continuation) = AsyncStream<SpeechBridge.Event>.makeStream()
            let capture = SpeechBridge(continuation)
            bridge = capture
            capture.start()
            for await event in events {
                guard !Task.isCancelled, ownsDraft(store) else { return }
                switch event {
                case .recording:
                    phase = .recording
                    feedback = .started
                    timeout = Task {
                        do { try await Task.sleep(for: .seconds(55)) } catch { return }
                        finish(store)
                    }
                case let .transcript(text, complete):
                    if !text.isEmpty { reconcile(text, in: store) }
                    if complete {
                        phase = .transcribing
                        final = true
                    }
                    reveal(store)
                case let .failed(message):
                    fail(store, message)
                }
            }
        }
    }

    func finish(_ store: any DictationDraft) {
        guard phase == .recording, ownsDraft(store) else { return }
        phase = .transcribing
        feedback = .stopped
        bridge?.finish()
        timeout?.cancel()
        timeout = Task {
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            guard ownsDraft(store) else { return }
            if target.isEmpty { fail(store, "没有识别出文字，请重试。") }
            else {
                visible = target
                store.draft = displayedDraft
                reset(.success)
            }
        }
    }

    // Keep user edits, device replacement and a different conversation out of this session.
    private func ownsDraft(_ store: any DictationDraft) -> Bool {
        guard owner == store.dictationID, store.draft == displayedDraft else {
            cancel()
            return false
        }
        return true
    }

    private func reconcile(_ text: String, in store: any DictationDraft) {
        target = text
        // Correct the already visible range in place, even for an early homophone.
        // Only newly spoken Characters should type out again.
        let common = zip(visible, text).prefix { $0.0 == $0.1 }.count
        let suffix = text.dropFirst(common)
        let replacement = suffix.prefix(visible.count - common)
        let corrected = String(visible.prefix(common)) + String(replacement)
        pending = suffix.dropFirst(replacement.count)
        if visible != corrected {
            visible = corrected
            store.draft = displayedDraft
        }
    }

    private func reveal(_ store: any DictationDraft) {
        guard pacer == nil else { return }
        pacer = Task {
            let clock = ContinuousClock()
            while !Task.isCancelled, ownsDraft(store) {
                if pending.isEmpty {
                    pacer = nil
                    if final { reset(.success) }
                    return
                }
                if reduced {
                    visible = target
                    pending = ""
                } else {
                    visible.append(pending.removeFirst())
                }
                store.draft = displayedDraft
                if pending.isEmpty { continue }
                let delay = max(2, min(28, 360 / pending.count))
                do { try await clock.sleep(for: .milliseconds(delay)) } catch { return }
            }
        }
    }

    private func fail(_ store: any DictationDraft, _ message: String) {
        if !target.isEmpty {
            visible = target
            store.draft = displayedDraft
        }
        reset(.error)
        store.error = message
    }

    func cancel(restoring store: (any DictationDraft)? = nil) {
        guard phase != .idle else { return }
        if let store, store.dictationID == owner, store.draft == displayedDraft, store.draft != baseDraft {
            store.draft = baseDraft
        }
        reset(.cancelled)
    }

    private func reset(_ result: Feedback) {
        listener?.cancel()
        listener = nil
        timeout?.cancel()
        timeout = nil
        pacer?.cancel()
        pacer = nil
        bridge?.cancel()
        bridge = nil
        owner = nil
        baseDraft = ""
        visible = ""
        target = ""
        pending = ""
        final = false
        phase = .idle
        feedback = result
    }
}
