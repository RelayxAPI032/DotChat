import AVFoundation
import Speech
import SwiftUI

/// The capture stays on device and is discarded after transcription.
@MainActor @Observable final class Dictation {
    enum Phase { case idle, permission, recording, transcribing }
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var timeout: Task<Void,Never>?
    @ObservationIgnored private var capture: URL?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var audioActive = false
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?

    private static func authorized() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning:status == .authorized)
            }
        }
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
                guard let speech = SFSpeechRecognizer(locale:Locale(identifier:"zh-CN")),
                      speech.supportsOnDeviceRecognition else {
                    cancel()
                    store.error = "此设备暂时无法离线识别普通话。可以使用系统键盘听写。"
                    return
                }
                recognizer = speech
                do {
                    let audio = AVAudioSession.sharedInstance()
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
        guard let capture, let recognizer, store.current.id == owner else { cancel();return }
        let ticket = session
        phase = .transcribing
        let request = SFSpeechURLRecognitionRequest(url:capture)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        recognition = recognizer.recognitionTask(with:request) { [weak self] result, error in
            guard result?.isFinal == true || error != nil else { return }
            let transcript = result?.bestTranscription.formattedString
            Task { @MainActor [weak self] in
                guard let self, self.session == ticket else { return }
                defer { self.cancel() }
                guard self.owner == store.current.id else { return }
                if let transcript, !transcript.isEmpty { store.draft += transcript }
                else { store.error = "没有识别出文字，请重试或使用键盘听写。" }
            }
        }
        timeout = Task {
            try? await Task.sleep(for:.seconds(30))
            guard !Task.isCancelled, session == ticket else { return }
            cancel()
            store.error = "离线识别超时，请尝试更短的录音。"
        }
    }

    func cancel() {
        session = UUID()
        owner = nil
        timeout?.cancel()
        timeout = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        stopAudio()
        if let capture { try? FileManager.default.removeItem(at:capture) }
        capture = nil
        phase = .idle
    }
}
