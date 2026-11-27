import AVFoundation
import Foundation
import Observation
import Speech

/// Push-to-talk errand dictation. On-device recognition when available so
/// errands never leave the phone until the final text is sent to /errands.
@MainActor
@Observable
final class VoiceErrandCapture {
    enum State: Equatable {
        case idle, listening, denied
        case failed(String)
    }

    private(set) var transcript = ""
    private(set) var state: State = .idle

    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?

    func start() async {
        guard state != .listening else { return }
        guard await Self.requestSpeechAuthorization(), await AVAudioApplication.requestRecordPermission() else {
            state = .denied
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            state = .failed("Speech recognition unavailable")
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .allowBluetooth])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            request.addsPunctuation = true
            self.request = request

            let input = audioEngine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0),
                             block: Self.makeTap(request))
            audioEngine.prepare()
            try audioEngine.start()

            transcript = ""
            state = .listening
            task = recognizer.recognitionTask(with: request, resultHandler: Self.makeResultHandler(self))
        } catch {
            stop()
            state = .failed(error.localizedDescription)
        }
    }

    /// Stops listening and returns the final transcript.
    @discardableResult
    func stop() -> String {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.finish()
        request = nil
        task = nil
        if state == .listening { state = .idle }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return transcript
    }

    private func receive(text: String?, isFinal: Bool, error: String?) {
        if let text { transcript = text }
        if let error, transcript.isEmpty { state = .failed(error) }
        if isFinal || error != nil { _ = stop() }
    }

    // These callbacks run on audio / recognition threads, so they are built in a
    // nonisolated context and hop to the main actor with only Sendable values.

    private nonisolated static func makeTap(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func makeResultHandler(
        _ owner: VoiceErrandCapture
    ) -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let message = error?.localizedDescription
            Task { @MainActor in owner?.receive(text: text, isFinal: isFinal, error: message) }
        }
    }

    private nonisolated static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}
