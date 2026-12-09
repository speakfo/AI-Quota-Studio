//
//  AntigravityCollector.swift
//  Shared
//
//  Antigravity (AGY) quota collector.
//

import Foundation
import os

private let logger = Logger(subsystem: "AIQuotaStudio", category: "AntigravityCollector")

enum AntigravityCollector {
    static func fetch(timeout: TimeInterval = 30) -> Result<QuotaSnapshot, CollectorError> {
        guard let binary = CLILocator.find("agy") else {
            return .failure(.notInstalled("agy"))
        }
        logger.debug("Running agy at \(binary)")

        guard let rawString = CLIRunner.run(
            binary: binary,
            arguments: ["--print-timeout", "30s", "-p", "/usage"],
            timeout: timeout
        ), !rawString.isBlank else {
            return .failure(.noResponse("agy"))
        }
        guard let snapshot = parse(rawString) else {
            return .failure(.unparsable("agy"))
        }
        return .success(snapshot)
    }

    /// `agy -p /usage` prints a tab-separated table: family, window, remaining, reset time.
    static func parse(_ output: String) -> QuotaSnapshot? {
        var limits = Limits()
        for line in output.components(separatedBy: .newlines) {
            let cols = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard cols.count >= 3 else { continue }

            // The header line and anything that is not a percentage are filtered out here.
            let remainingStr = cols[2].replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
            guard let remaining = Double(remainingStr) else { continue }

            limits.add(
                family: cols[0],
                window: cols[1],
                QuotaWindow(
                    usedPercentage: usedPercent(remainingFraction: remaining / 100),
                    resetsAt: cols.count >= 4 ? parseDate(cols[3]) : nil
                )
            )
        }

        return limits.snapshot
    }

    // MARK: - Parsing rules

    /// Family-wide limits ("Gemini Models" / "Weekly Limit Remaining") go to `windows`.
    /// Per-model limits ("Gemini 4 Argon" / "Gemini 4 Argon Weekly Limit") name the model
    /// in the window label and go to `models`: they must not overwrite the family's limit.
    private struct Limits {
        var windows: [String: QuotaWindow] = [:]
        var models: [ModelQuota] = []

        mutating func add(family: String, window: String, _ quota: QuotaWindow) {
            guard let key = windowKey(family: family, window: window) else { return }
            if window.localizedCaseInsensitiveContains(family) {
                models.append(ModelQuota(name: family, key: key, window: quota))
            } else {
                windows[key] = quota
            }
        }

        var snapshot: QuotaSnapshot? {
            guard !windows.isEmpty || !models.isEmpty else { return nil }
            return QuotaSnapshot(
                updatedAt: Date(),
                source: "antigravity-usage",
                windows: windows,
                models: models.isEmpty ? nil : models
            )
        }
    }

    /// Key in `QuotaSnapshot.windows`: Gemini models go to the main windows,
    /// Claude/GPT to the `_claude_gpt` ones. nil — skip the line.
    private static func windowKey(family: String, window: String) -> String? {
        let suffix: String
        if family.localizedCaseInsensitiveContains("gemini") {
            suffix = ""
        } else if ["claude", "gpt", "opus", "3p"].contains(where: family.localizedCaseInsensitiveContains) {
            suffix = "_claude_gpt"
        } else {
            return nil
        }

        let base: String
        if window.localizedCaseInsensitiveContains("five") || window.localizedCaseInsensitiveContains("5h") {
            base = QuotaSnapshot.fiveHourKey
        } else if window.localizedCaseInsensitiveContains("week") || window.localizedCaseInsensitiveContains("7d") {
            base = QuotaSnapshot.sevenDayKey
        } else {
            return nil
        }
        return base + suffix
    }

    private static func usedPercent(remainingFraction: Double) -> Double {
        let used = ((1 - remainingFraction) * 100 * 100).rounded() / 100
        return min(max(used, 0), 100)
    }

    private static func parseDate(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
