/// CLIRunner — Centralized utility for running darkbloom subcommands.
///
/// Every feature in the app (doctor, wallet, earnings, enroll, models, status)
/// shells out to the Rust `darkbloom` binary. This class centralizes
/// Process management, binary resolution, and output capture.

import Foundation

/// Result of a CLI command execution.
struct CLIResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var success: Bool { exitCode == 0 }

    /// Combined stdout + stderr output.
    var output: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// Runs darkbloom subcommands and captures output.
final class CLIRunner {

    /// Resolve the path to the darkbloom binary.
    ///
    /// Searches in order:
    ///   1. `~/.darkbloom/bin/darkbloom` (shared install, preferred)
    ///   2. Inside the app bundle (fallback for first-run before CLI install)
    ///   3. PATH lookup
    static func resolveBinaryPath() -> String? {
        let fm = FileManager.default

        // 1. ~/.darkbloom/bin/darkbloom (shared with CLI — single source of truth)
        let home = fm.homeDirectoryForCurrentUser
        let homeBin = home.appendingPathComponent(".darkbloom/bin/darkbloom").path
        if fm.isExecutableFile(atPath: homeBin) {
            return homeBin
        }

        // 2. Inside app bundle (fallback)
        if let bundlePath = Bundle.main.executablePath {
            let bundleDir = (bundlePath as NSString).deletingLastPathComponent
            let adjacent = (bundleDir as NSString).appendingPathComponent("darkbloom")
            if fm.isExecutableFile(atPath: adjacent) {
                return adjacent
            }
        }

        // 3. PATH lookup
        let whichProcess = Process()
        let whichPipe = Pipe()
        whichProcess.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        whichProcess.arguments = ["darkbloom"]
        whichProcess.standardOutput = whichPipe
        whichProcess.standardError = FileHandle.nullDevice
        do {
            try whichProcess.run()
            // Drain stdout before waiting to avoid a pipe-buffer deadlock
            // (macOS pipe buffers are ~512B; waiting before reading can hang
            // a child that fills the buffer).
            let data = whichPipe.fileHandleForReading.readDataToEndOfFile()
            whichProcess.waitUntilExit()
            if whichProcess.terminationStatus == 0 {
                if let path = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty {
                    return path
                }
            }
        } catch {}

        return nil
    }

    /// Run a darkbloom subcommand and wait for completion.
    ///
    /// - Parameter args: Arguments to pass (e.g., `["doctor", "--coordinator", url]`)
    /// - Returns: CLIResult with exit code, stdout, and stderr
    static func run(_ args: [String]) async throws -> CLIResult {
        guard let binaryPath = resolveBinaryPath() else {
            return CLIResult(
                exitCode: -1,
                stdout: "",
                stderr: "darkbloom binary not found"
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: binaryPath)
                proc.arguments = args

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                // Inherit the user's PATH for finding python, vllm-mlx, etc.
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let extraPaths = [
                    "\(home)/.darkbloom/bin",
                    "\(home)/.darkbloom/python/bin",
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                ]
                let existingPath = env["PATH"] ?? "/usr/bin:/bin"
                env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
                proc.environment = env

                do {
                    try proc.run()

                    // Read stdout and stderr concurrently BEFORE waiting for
                    // exit. macOS pipe buffers hold only ~512 bytes; if the
                    // child fills either pipe it blocks in write() while the
                    // parent blocks in waitUntilExit() — a deadlock. Draining
                    // both on separate queues also prevents one pipe filling
                    // while we block reading the other.
                    var outData = Data()
                    var errData = Data()
                    let ioGroup = DispatchGroup()
                    let ioQueue = DispatchQueue(label: "cli.pipe.read", attributes: .concurrent)
                    ioGroup.enter()
                    ioQueue.async {
                        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    ioQueue.async {
                        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        ioGroup.leave()
                    }
                    ioGroup.wait()
                    proc.waitUntilExit()

                    let result = CLIResult(
                        exitCode: proc.terminationStatus,
                        stdout: String(data: outData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                        stderr: String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Run a subcommand with streaming line-by-line output.
    ///
    /// - Parameters:
    ///   - args: Arguments for darkbloom
    ///   - onLine: Called for each line of combined stdout/stderr output
    /// - Returns: The process for lifecycle management (caller should retain)
    static func stream(
        _ args: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) throws -> Process {
        guard let binaryPath = resolveBinaryPath() else {
            throw CLIError.binaryNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = ["\(home)/.darkbloom/bin", "\(home)/.darkbloom/python/bin", "/opt/homebrew/bin"]
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
        proc.environment = env

        let handleData: @Sendable (FileHandle) -> Void = { handle in
            let data = handle.availableData
            guard !data.isEmpty,
                  let text = String(data: data, encoding: .utf8) else { return }
            for line in text.components(separatedBy: .newlines) where !line.isEmpty {
                onLine(line)
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = handleData
        errPipe.fileHandleForReading.readabilityHandler = handleData

        try proc.run()
        return proc
    }

    /// Run a simple shell command (not darkbloom).
    static func shell(_ command: String) async -> CLIResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-c", command]

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()

                    // Read stdout and stderr concurrently BEFORE waiting for
                    // exit. macOS pipe buffers hold only ~512 bytes; if the
                    // child fills either pipe it blocks in write() while the
                    // parent blocks in waitUntilExit() — a deadlock. Draining
                    // both on separate queues also prevents one pipe filling
                    // while we block reading the other.
                    var outData = Data()
                    var errData = Data()
                    let ioGroup = DispatchGroup()
                    let ioQueue = DispatchQueue(label: "cli.pipe.read", attributes: .concurrent)
                    ioGroup.enter()
                    ioQueue.async {
                        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    ioQueue.async {
                        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        ioGroup.leave()
                    }
                    ioGroup.wait()
                    proc.waitUntilExit()

                    continuation.resume(returning: CLIResult(
                        exitCode: proc.terminationStatus,
                        stdout: String(data: outData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                        stderr: String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    ))
                } catch {
                    continuation.resume(returning: CLIResult(
                        exitCode: -1, stdout: "", stderr: error.localizedDescription
                    ))
                }
            }
        }
    }
}

enum CLIError: LocalizedError {
    case binaryNotFound

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "darkbloom binary not found. Run the installer first."
        }
    }
}
