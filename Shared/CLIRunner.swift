//
//  CLIRunner.swift
//  Shared
//
//  Single entry point for running external CLIs (claude, agy, codex) from the background app.
//

import Foundation
import os

private let logger = Logger(subsystem: "AIQuotaStudio", category: "CLIRunner")

/// Safe launching of the quota-collecting CLIs.
///
/// Solves three problems that made background `agy` polls open a Google
/// sign-in tab in the browser:
///
/// 1. **The CLI must not be able to open a browser.** When silent auth fails,
///    `agy` falls back to interactive OAuth and calls `open <url>`. A stub
///    `open` is put first in `PATH`, so a background process physically
///    cannot open a tab.
/// 2. **Wall-clock timeouts.** `DispatchTime` stops while the system sleeps,
///    so a hung process lived for tens of minutes instead of 30 seconds.
/// 3. **Hard termination.** SIGTERM, then SIGKILL if that did not help, to the
///    whole process group. Running processes are registered so they can be
///    killed before sleep.
enum CLIRunner {

    // MARK: - Browser stub

    private static let shimDirectoryName = "AIQuotaNoBrowser"

    private static let shimScriptBody = """
    #!/bin/sh
    # AI Quota Studio stub: the background quota collector must not open
    # a browser. Without it, agy opened a Google sign-in tab whenever its
    # silent auth failed.
    exit 0
    """

    /// Directory with the stub `open`, placed first in `PATH`.
    /// Stored under `Application Support/AIQuota` (not `$TMPDIR`, which macOS
    /// `dirhelper` purges after 3 days) and verified before every CLI run.
    private static func ensureShimDirectory() -> URL? {
        let base = QuotaStore.directory ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent(shimDirectoryName, isDirectory: true)
        let script = directory.appendingPathComponent("open")

        if FileManager.default.isExecutableFile(atPath: script.path) {
            return directory
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try shimScriptBody.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            return directory
        } catch {
            logger.error("Failed to create the open stub: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Registry of running processes

    private static let lock = NSLock()
    private static var active: [Process] = []
    /// Set between `suspend()` and `resume()`: no CLI may start.
    private static var suspendedAt: Date?
    private static var suspendCount = 0
    /// After wake-up no CLI starts before this moment, so the network can come back.
    private static var notBefore = Date.distantPast

    /// Launches the process unless CLIs are blocked, and registers it in the
    /// same critical section, so `suspend()` cannot miss a process starting at
    /// that very moment. Checked here rather than by the caller: a poll that
    /// began before sleep must not start its next CLI right after wake-up.
    private static func launch(_ process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard suspendedAt == nil, Date() >= notBefore else { return false }
        try process.run()
        active.append(process)
        return true
    }

    private static func unregister(_ process: Process) {
        lock.lock()
        active.removeAll { $0 === process }
        lock.unlock()
    }

    /// How many times CLIs have been suspended. A poll compares it before and
    /// after a run: a change means the run was cut short by sleep.
    static var suspensionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return suspendCount
    }

    /// When CLIs were suspended; nil — not suspended.
    static var suspendedSince: Date? {
        lock.lock(); defer { lock.unlock() }
        return suspendedAt
    }

    /// Whether a CLI may start now: not suspended and past the wake-up pause.
    static var mayRun: Bool {
        lock.lock(); defer { lock.unlock() }
        return suspendedAt == nil && Date() >= notBefore
    }

    /// Kills all running CLIs and blocks new ones until `resume()`. Called
    /// before the system sleeps: a process that survives sleep loses its
    /// connections and internal deadlines, after which `agy` decides it is
    /// signed out.
    static func suspend() {
        lock.lock()
        suspendedAt = Date()
        suspendCount += 1
        let processes = active
        lock.unlock()

        // Every registered run is still waiting for its output, even if the CLI
        // itself has exited: a descendant may hold stdout, so the whole group goes.
        for process in processes {
            logger.notice("Killing CLI before system sleep: pid \(process.processIdentifier)")
            signalGroup(of: process, SIGTERM)
        }
        // The system grants sleep observers a few seconds; one is enough for a
        // CLI to exit on SIGTERM, the rest get SIGKILL.
        // Waits for whole groups: the CLI may be gone while a descendant still runs.
        let groupAlive = { (process: Process) in kill(-process.processIdentifier, 0) == 0 }
        let deadline = Date().addingTimeInterval(1)
        while processes.contains(where: groupAlive) && Date() < deadline {
            usleep(50_000)
        }
        for process in processes {
            signalGroup(of: process, SIGKILL)
        }
    }

    /// Allows CLIs to run again from `notBefore` on.
    static func resume(notBefore date: Date) {
        lock.lock()
        suspendedAt = nil
        notBefore = date
        lock.unlock()
    }

    // MARK: - Running

    /// An empty directory of our own to run CLIs in.
    private static func ensureWorkingDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AIQuotaCLI", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs a CLI and returns its stdout, whatever the exit status: a CLI may
    /// print the answer and still exit non-zero. nil — it did not start,
    /// timed out or was killed by a signal.
    /// - Parameters:
    ///   - input: what to write to stdin. stdin stays open until the end — servers
    ///     like `codex app-server` exit on EOF before they get to answer.
    ///   - timeout: wall-clock limit; after it the process is killed.
    ///   - isComplete: for long-lived processes: once stdout satisfies it, the
    ///     process is killed and the collected output is returned.
    static func run(
        binary: String,
        arguments: [String],
        input: String? = nil,
        timeout: TimeInterval,
        until isComplete: ((String) -> Bool)? = nil
    ) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Without the stub a CLI could open a browser tab: better no data than that.
        guard let shim = ensureShimDirectory() else {
            logger.error("Not running \(binary): the open stub is missing")
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        // Not the home directory: `claude` looks around its working directory, and
        // from `~` it touches ~/Documents, which pops up a privacy prompt.
        process.currentDirectoryURL = ensureWorkingDirectory()
        process.environment = environment(home: home.path, binary: binary, shim: shim)

        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let output = OutputBuffer()
        let finished = DispatchSemaphore(value: 0)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if output.markDone() { finished.signal() }
            } else if output.append(chunk, isComplete: isComplete) {
                finished.signal()
            }
        }

        do {
            guard try launch(process) else {
                stdout.fileHandleForReading.readabilityHandler = nil
                logger.debug("Not running \(binary): CLIs are suspended for sleep")
                return nil
            }
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            logger.error("Failed to launch \(binary): \(error.localizedDescription)")
            return nil
        }

        defer {
            unregister(process)
            stdout.fileHandleForReading.readabilityHandler = nil
            try? stdin?.fileHandleForWriting.close()
        }

        if let input, let stdin {
            // A CLI that died before reading stdin must not take the app down with SIGPIPE.
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        }

        // wallTimeout on purpose: plain DispatchTime does not advance while the system sleeps.
        let timedOut = finished.wait(wallTimeout: .now() + timeout) == .timedOut
        if timedOut {
            logger.warning("\(binary) exceeded \(timeout, format: .fixed(precision: 0)) s — killing it")
        }
        // A closed stdout usually means the process is exiting; give it a couple
        // of seconds to finish on its own. Long-lived ones (isComplete) are killed
        // at once, unless stdout closed before the answer came.
        var killedBySignal = false
        if !timedOut && !output.isComplete {
            waitForExit(process, seconds: 2)
            // Crashed or killed from outside: its output is not an answer.
            killedBySignal = !process.isRunning && process.terminationReason == .uncaughtSignal
        }
        // After a timeout the CLI itself may be gone while a descendant still
        // holds stdout open, so the group is killed either way.
        if process.isRunning || timedOut {
            terminate(process, binary: binary)
        }
        if timedOut { return nil }
        if killedBySignal {
            logger.warning("\(binary) was killed by a signal")
            return nil
        }

        guard let text = String(data: output.data, encoding: .utf8) else {
            logger.error("Could not decode \(binary) stdout as UTF-8")
            return nil
        }
        return text
    }

    /// SIGTERM to the CLI and its descendants, SIGKILL to whatever is left
    /// after 3 seconds.
    private static func terminate(_ process: Process, binary: String) {
        signalGroup(of: process, SIGTERM)
        waitForExit(process, seconds: 3)
        if process.isRunning {
            logger.warning("\(binary) ignored SIGTERM — sending SIGKILL")
        }
        signalGroup(of: process, SIGKILL)
    }

    private static func environment(home: String, binary: String, shim: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment

        // The stub goes first to shadow the system /usr/bin/open.
        var parts = [shim.path]
        // The CLI's own directory: npm installs via nvm keep node next to it,
        // and a `#!/usr/bin/env node` script cannot start without it.
        parts.append(URL(fileURLWithPath: binary).deletingLastPathComponent().path)
        parts += ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        if let existing = env["PATH"], !existing.isEmpty {
            parts.append(existing)
        }

        env["PATH"] = parts.joined(separator: ":")
        env["HOME"] = home
        // Some CLIs open links via $BROWSER, bypassing `open`.
        env["BROWSER"] = shim.appendingPathComponent("open").path
        return env
    }

    private static func waitForExit(_ process: Process, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
    }

    /// `Process` starts the CLI as the leader of its own process group, so the
    /// group holds the CLI and everything it spawned, and nothing of ours.
    /// A descendant that ignores SIGTERM would otherwise outlive the timeout.
    private static func signalGroup(of process: Process, _ signal: Int32) {
        kill(-process.processIdentifier, signal)
    }
}

/// stdout accumulator written by readabilityHandler from another thread.
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var done = false
    private var matched = false

    /// The `isComplete` condition held, as opposed to stdout reaching EOF.
    var isComplete: Bool {
        lock.lock(); defer { lock.unlock() }
        return matched
    }

    var data: Data {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    /// true exactly once, when the output becomes "complete".
    func append(_ chunk: Data, isComplete: ((String) -> Bool)?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        buffer.append(chunk)
        guard !done, let isComplete, isComplete(String(decoding: buffer, as: UTF8.self)) else { return false }
        done = true
        matched = true
        return true
    }

    /// true if the output was never deemed complete before EOF.
    func markDone() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return false }
        done = true
        return true
    }
}

extension String {
    /// Empty or whitespace only: a CLI that printed nothing did not answer.
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

// MARK: - Collector errors

/// Why a collector returned no data — shown in the menu and the widget
/// instead of an empty card.
enum CollectorError: Error, Equatable, Codable {
    /// The CLI was found neither in the usual directories nor in the login shell PATH.
    case notInstalled(String)
    /// The CLI failed to start, printed nothing, crashed or did not finish within the timeout.
    case noResponse(String)
    /// The CLI answered, but there are no quotas in the output: signed out, or
    /// the service sent no limits this time (it happens while signed in).
    case unparsable(String)

    /// Localized; used in logs too, where the language does not matter.
    nonisolated var message: String {
        switch self {
        case .notInstalled(let cli): return L10n.tr("%@ not found — install the CLI or add it to PATH", cli)
        case .noResponse(let cli): return L10n.tr("%@ did not respond", cli)
        case .unparsable(let cli): return L10n.tr("%@ returned no quotas — check the network and that you are signed in", cli)
        }
    }

    /// Short version for the widget header, which fits only a couple of words.
    var shortMessage: String {
        switch self {
        case .notInstalled(let cli): return L10n.tr("%@ not found", cli)
        case .noResponse(let cli): return L10n.tr("%@ not responding", cli)
        case .unparsable(let cli): return L10n.tr("no quotas from %@", cli)
        }
    }
}
