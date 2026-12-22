import AVFoundation
import Foundation
@preconcurrency import WhisperKit

@MainActor
final class VoiceTranscriber: NSObject, AVAudioRecorderDelegate {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
        case failed(String)
    }

    var onStateChanged: ((State) -> Void)?
    var onTranscript: ((String) -> Void)?

    private var state: State = .idle {
        didSet { onStateChanged?(state) }
    }
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var whisperKit: WhisperKit?
    private let cohere = CohereTranscriber()

    static let useWhisperKey = "UseWhisperForTranscription"

    func toggleRecording() {
        switch state {
        case .idle, .failed:
            startRecording()
        case .recording:
            stopRecording()
        case .transcribing:
            break
        }
    }

    private func startRecording() {
        Task {
            let granted = await requestMicrophoneAccess()
            guard granted else {
                state = .failed("Microphone access denied")
                return
            }

            do {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("denote-transcription-\(UUID().uuidString)")
                    .appendingPathExtension("wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16_000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false
                ]
                let recorder = try AVAudioRecorder(url: url, settings: settings)
                recorder.delegate = self
                recorder.isMeteringEnabled = false
                recorder.prepareToRecord()
                guard recorder.record() else {
                    state = .failed("Could not start recording")
                    return
                }
                self.recorder = recorder
                recordingURL = url
                state = .recording
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func stopRecording() {
        recorder?.stop()
        recorder = nil

        guard let recordingURL else {
            state = .idle
            return
        }
        self.recordingURL = nil
        transcribe(url: recordingURL)
    }

    private func transcribe(url: URL) {
        state = .transcribing
        Task {
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let text = try await transcript(for: url)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                if text.isEmpty {
                    state = .idle
                    return
                }
                onTranscript?(text)
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func transcript(for url: URL) async throws -> String {
        if !UserDefaults.standard.bool(forKey: Self.useWhisperKey), CohereTranscriber.isInstalled {
            do {
                return try await cohere.transcribe(url)
            } catch {
                NSLog("Cohere transcription failed. Falling back to Whisper Small. %@", error.localizedDescription)
            }
        }

        if whisperKit == nil {
            whisperKit = try await WhisperKit(WhisperKitConfig(model: "small"))
        }
        guard let whisperKit else {
            throw CocoaError(.fileReadUnknown)
        }
        return try await whisperKit.transcribe(audioPath: url.path).map(\.text).joined(separator: " ")
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
