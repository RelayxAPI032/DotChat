import AVFoundation
import Speech
import SwiftUI
import os

private final class SpeechHandle: @unchecked Sendable {
    private struct State {
        var recognizer: SFSpeechRecognizer?
        var task: SFSpeechRecognitionTask?
        var cancelled = false
        var attempt = 0
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func begin(_ speech: SFSpeechRecognizer) -> Int? {
        state.withLockUnchecked { state in
            guard !state.cancelled else { return nil }
            state.attempt += 1
            state.recognizer = speech
            return state.attempt
        }
    }

    func retain(_ task: SFSpeechRecognitionTask, attempt: Int) {
        let kept = state.withLockUnchecked { state in
            guard !state.cancelled, state.attempt == attempt else { return false }
            state.task = task
            return true
        }
        if !kept { task.cancel() }
    }

    func cancel() {
        let task = state.withLockUnchecked { state in
            state.cancelled = true
            defer { state.task = nil; state.recognizer = nil }
            return state.task
        }
        task?.cancel()
    }
}

private final class InterruptionHandle: @unchecked Sendable {
    private let token: OSAllocatedUnfairLock<NSObjectProtocol?>

    init(_ token: NSObjectProtocol) { self.token = OSAllocatedUnfairLock<NSObjectProtocol?>(uncheckedState: token) }

    func cancel() {
        let observer = token.withLockUnchecked { value in
            defer { value = nil }
            return value
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    deinit { cancel() }
}

private enum SpeechBridge {
    nonisolated static func observeInterruptions(_ began: @Sendable @escaping () -> Void) -> InterruptionHandle {
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { notification in
            guard let kind = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  kind == AVAudioSession.InterruptionType.began.rawValue else { return }
            began()
        }
        return InterruptionHandle(token)
    }

    nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            let once = OSAllocatedUnfairLock(initialState: false)
            SFSpeechRecognizer.requestAuthorization { status in
                if claim(once) { continuation.resume(returning: status) }
            }
        }
    }

    nonisolated private static func claim(_ once: OSAllocatedUnfairLock<Bool>) -> Bool {
        once.withLock { done in
            guard !done else { return false }
            done = true
            return true
        }
    }

    nonisolated static func transcribe(url: URL, localeID: String,
        onComplete: @Sendable @escaping (Result<String, Error>) -> Void) -> SpeechHandle? {
        let handle = SpeechHandle()
        guard start(handle, url, localeID, local: true, completion: onComplete) else { return nil }
        return handle
    }

    nonisolated private static func start(_ handle: SpeechHandle, _ url: URL, _ localeID: String,
        local: Bool, completion: @Sendable @escaping (Result<String, Error>) -> Void) -> Bool {
        guard let speech = SFSpeechRecognizer(locale: Locale(identifier: localeID)) ?? SFSpeechRecognizer(),
              speech.isAvailable, let attempt = handle.begin(speech) else { return false }
        let request = SFSpeechURLRecognitionRequest(url: url)
        let offline = local && speech.supportsOnDeviceRecognition
        request.requiresOnDeviceRecognition = offline
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let once = OSAllocatedUnfairLock(initialState: false)
        let task = speech.recognitionTask(with: request) { [weak handle] result, error in
            guard let handle, result?.isFinal == true || error != nil, claim(once) else { return }
            if let result, result.isFinal {
                completion(.success(result.bestTranscription.formattedString))
            } else if let error {
                if offline && start(handle, url, localeID, local: false, completion: completion) { return }
                completion(.failure(error))
            }
        }
        handle.retain(task, attempt: attempt)
        return true
    }
}

@MainActor @Observable final class Dictation {
    enum Phase { case idle, permission, recording, transcribing }
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var recognition: SpeechHandle?
    @ObservationIgnored private var timeout: Task<Void,Never>?
    @ObservationIgnored private var capture: URL?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var audioActive = false
    @ObservationIgnored private var interruption: InterruptionHandle?

    private static func authorized() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        return await SpeechBridge.requestSpeechAuthorization() == .authorized
    }

    func toggle(_ store: Store) {
        switch phase {
        case .permission, .transcribing: cancel()
        case .recording: finish(store)
        case .idle:
            let ticket = UUID()
            session = ticket
            owner = store.current.id
            phase = .permission
            Task {
                let granted = await Self.authorized()
                guard session == ticket else { return }
                guard granted else {
                    cancel()
                    store.error = "请在系统设置中允许使用麦克风和语音识别。"
                    return
                }
                do {
                    let audio = AVAudioSession.sharedInstance()
                    interruption = SpeechBridge.observeInterruptions { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.session == ticket else { return }
                            self.cancel()
                            store.error = "录音已中断，请重新听写。"
                        }
                    }
                    try audio.setCategory(.record,mode:.measurement)
                    try audio.setActive(true)
                    audioActive = true
                    let url = URL.temporaryDirectory.appendingPathComponent(ticket.uuidString + ".m4a")
                    capture = url
                    let mic = try AVAudioRecorder(url:url, settings:[
                        AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:16000.0,
                        AVNumberOfChannelsKey:1, AVEncoderAudioQualityKey:AVAudioQuality.high.rawValue
                    ])
                    guard mic.record() else { throw APIError("录音没有启动") }
                    recorder = mic
                    phase = .recording
                    timeout = Task {
                        try? await Task.sleep(for:.seconds(55))
                        guard !Task.isCancelled, session == ticket else { return }
                        finish(store)
                    }
                } catch {
                    cancel()
                    store.error = "无法开始录音，请检查麦克风是否可用。"
                }
            }
        }
    }

    private func stopAudio() {
        recorder?.stop()
        recorder = nil
        if audioActive {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            audioActive = false
        }
    }

    private func finish(_ store: Store) {
        timeout?.cancel()
        stopAudio()
        guard let capture, store.current.id == owner else { cancel(); return }
        guard let size = try? capture.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            cancel()
            store.error = "没有录到声音，请重试。"
            return
        }
        let ticket = session
        phase = .transcribing
        recognition = SpeechBridge.transcribe(url: capture, localeID: "zh-CN") { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.session == ticket else { return }
                defer { self.cancel() }
                guard self.owner == store.current.id else { return }
                let text = (try? result.get())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else {
                    store.error = "没有识别出文字，请重试或使用键盘听写。"
                    return
                }
                if let last = store.draft.last, !last.isWhitespace { store.draft += " " }
                store.draft += text
            }
        }
        guard recognition != nil else {
            cancel()
            store.error = "语音识别暂不可用，请稍后重试。"
            return
        }
        timeout = Task {
            try? await Task.sleep(for:.seconds(30))
            guard !Task.isCancelled, session == ticket else { return }
            cancel()
            store.error = "语音识别超时，请尝试更短的录音。"
        }
    }

    func cancel() {
        session = UUID()
        owner = nil
        timeout?.cancel()
        timeout = nil
        recognition?.cancel()
        recognition = nil
        interruption?.cancel()
        interruption = nil
        stopAudio()
        if let capture { try? FileManager.default.removeItem(at:capture) }
        capture = nil
        phase = .idle
    }
}
