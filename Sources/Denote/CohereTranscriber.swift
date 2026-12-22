import Darwin
import Foundation

/// An offline worker that keeps the MLX model loaded between notes.
final class CohereTranscriber: @unchecked Sendable {
    private static let runtime = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".local/share/denote/transcription")
    private static let python = runtime.appending(path: "venv/bin/python")
    private static let modelPath = runtime.appending(path: "model-path")

    // Process and pipe access is confined to this queue, including blocking reads.
    private let queue = DispatchQueue(label: "local.denote.cohere", qos: .userInitiated)
    private var worker: Worker?

    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: python.path) &&
            (try? installedModel()) != nil
    }

    private static func installedModel() throws -> String {
        let path = try String(contentsOf: modelPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard FileManager.default.isReadableFile(atPath: URL(fileURLWithPath: path)
            .appending(path: "model.safetensors").path) else {
            throw WorkerError("Cohere model files are missing")
        }
        return path
    }

    func transcribe(_ audio: URL) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let worker = try self.runningWorker()
                    continuation.resume(returning: try worker.transcribe(audio))
                } catch {
                    self.worker = nil
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runningWorker() throws -> Worker {
        if let worker, worker.process.isRunning { return worker }
        let worker = try Worker(model: Self.installedModel())
        self.worker = worker
        return worker
    }

    private struct WorkerError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) {
            errorDescription = message
        }
    }

    private final class Worker {
        struct Response: Decodable {
            let text: String?
            let error: String?
        }

        let process = Process()
        private let input = Pipe()
        private let output = Pipe()

        init(model: String) throws {
            guard let script = Bundle.module.url(forResource: "cohere-transcribe", withExtension: "py") else {
                throw WorkerError("Cohere transcription helper is missing")
            }
            process.executableURL = CohereTranscriber.python
            process.arguments = [script.path, model]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw WorkerError("Could not configure the Cohere transcription pipe")
            }
            try process.run()
        }

        deinit {
            if process.isRunning { process.terminate() }
        }

        func transcribe(_ audio: URL) throws -> String {
            var request = try JSONEncoder().encode(audio.path)
            request.append(0x0A)
            try input.fileHandleForWriting.write(contentsOf: request)

            // Allow for cold start and up to real-time processing of the PCM recording.
            let size = (try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let deadline = Date().addingTimeInterval(60 + Double(size) / 32_000)
            let reader = output.fileHandleForReading
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var data = Data()
            while data.last != 0x0A {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0, poll(&descriptor, 1, Int32(clamping: Int(remaining * 1_000))) > 0 else {
                    throw WorkerError("Cohere transcription did not respond")
                }
                let chunk = reader.availableData
                guard !chunk.isEmpty else {
                    throw WorkerError("Cohere transcription worker stopped")
                }
                data.append(chunk)
            }
            let response = try JSONDecoder().decode(Response.self, from: data)
            guard let text = response.text else {
                throw WorkerError(response.error ?? "Cohere returned no result")
            }
            return text
        }
    }
}
