//
//  CLILocator.swift
//  Shared
//
//  Locates the claude, agy and codex executables.
//

import Foundation
import os

private let logger = Logger(subsystem: "AIQuotaStudio", category: "CLILocator")

/// A menu bar app starts with a trimmed PATH (`/usr/bin:/bin:…`), so CLIs
/// installed via npm, nvm, volta or bun are not found by themselves.
/// First the usual directories are checked, then the user's login shell is asked:
/// it reads .zprofile/.zshrc and sees the same PATH as the terminal.
enum CLILocator {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    /// When a CLI was last not found. The login shell lookup runs the user's
    /// rc files, so a CLI that is not installed is looked up again only after
    /// `missRetryInterval` or `forgetMisses()`.
    private static var misses: [String: Date] = [:]
    private static let missRetryInterval: TimeInterval = 60 * 60

    static func find(_ name: String) -> String? {
        lock.lock()
        let cached = cache[name]
        let missedAt = misses[name]
        lock.unlock()
        if let cached, isExecutable(cached) {
            return cached
        }
        // The usual directories are cheap to check every time.
        if let missedAt, Date().timeIntervalSince(missedAt) < missRetryInterval {
            return knownLocation(name).map { remember($0, for: name) }
        }

        if let found = knownLocation(name) {
            return remember(found, for: name)
        }
        switch loginShellLookup(name) {
        case .found(let path):
            return remember(path, for: name)
        case .notFound:
            logger.error("\(name) not found in the usual directories or the login shell PATH")
            lock.lock()
            misses[name] = Date()
            lock.unlock()
            return nil
        case .failed:
            // Timed out or cut short by sleep: says nothing about the CLI.
            return nil
        }
    }

    /// After the user asks to refresh: they may have just installed a CLI.
    static func forgetMisses() {
        lock.lock()
        misses.removeAll()
        lock.unlock()
    }

    private static func remember(_ found: String, for name: String) -> String {
        logger.debug("\(name) found: \(found)")

        lock.lock()
        cache[name] = found
        misses[name] = nil
        lock.unlock()
        return found
    }

    private static func knownLocation(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = [
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.bun/bin"
        ]
        return directories
            .map { "\($0)/\(name)" }
            .first { isExecutable($0) }
    }

    /// Lookup in the PATH of an interactive login shell: this picks up both
    /// .zprofile and nvm, which is usually initialized in .zshrc. `whence -p` (zsh)
    /// and `type -P` (bash) look for an actual file, so aliases and wrapper
    /// functions like `agy() { … }` do not get in the way.
    private enum LookupResult {
        case found(String)
        case notFound
        case failed
    }

    private static func loginShellLookup(_ name: String) -> LookupResult {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        guard let output = CLIRunner.run(
            binary: shell,
            arguments: ["-l", "-i", "-c", "whence -p \(name) 2>/dev/null || type -P \(name) 2>/dev/null || command -v \(name)"],
            timeout: 10
        ) else {
            return .failed
        }

        // rc files may print things — take the last line with an absolute path.
        let path = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") && isExecutable($0) }
        return path.map(LookupResult.found) ?? .notFound
    }

    private static func isExecutable(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }
}
