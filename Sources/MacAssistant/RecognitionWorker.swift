import Foundation
import ImageIO
import os

// Vision retains its models and scratch buffers for the lifetime of its process.
// Run one job at a time in a short-lived copy of this executable. No source image
// or recognition result is passed via the command line or a temporary file.
enum RecognitionWorker {
    enum Mode: String { case screen, fast, accurate }
    struct Output: Codable {
        let text: String
        let qr: String
    }

    private static let argument = "--recognition-worker"
    private static let queue = DispatchQueue(label: "local.macassistant.recognition")

    // Called before initializing the menu bar, clipboard monitor, or global shortcuts.
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == argument else { return }
        guard args.count == 3, let mode = Mode(rawValue: args[2]) else { exit(EXIT_FAILURE) }
        do {
            guard let image = try FileHandle.standardInput.readToEnd() else { exit(EXIT_FAILURE) }
            let output = try recognize(image, mode: mode)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(output))
            exit(EXIT_SUCCESS)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    static func recognize(_ data: Data, mode: Mode) throws -> Output {
        switch mode {
        case .screen:
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let crop = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Output(text: try OCRVision.read(crop), qr: "")
        case .fast, .accurate:
            return try ClipContent.recognizeImage(data, accurate: mode == .accurate)
        }
    }

    static func run(_ image: Data, mode: Mode, executable: URL? = Bundle.main.executableURL) async throws -> Output {
        try Task.checkCancellation()
        guard let executable, executable.lastPathComponent == "MacAssistant" else {
            throw CocoaError(.executableNotLoadable)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument, mode.rawValue]
        process.qualityOfService = mode == .screen ? .userInitiated : .utility
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        try autoreleasepool {
                            guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                            return try exchange(image, with: process, cancelled: cancelled)
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            if process.isRunning { process.terminate() }
        }
    }

    private static func exchange(_ image: Data, with process: Process,
                                 cancelled: OSAllocatedUnfairLock<Bool>) throws -> Output {
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        // A cancelled worker may close its pipe while a large crop is being sent.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        defer {
            try? writer.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        // The child reads to EOF before writing its response. Drain that response
        // before waiting for exit so even a long transcription fits through the pipe.
        try writer.write(contentsOf: image)
        try writer.close()
        let data = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let data else { throw CocoaError(.fileReadUnknown) }
        return try JSONDecoder().decode(Output.self, from: data)
    }
}
