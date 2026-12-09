//
//  QuotaBridge.swift
//  AI Quota Studio
//
//  Background scheduler that runs the quota collectors and publishes results.
//

import AppKit
import CoreGraphics
import Foundation
import WidgetKit
import os

private let logger = Logger(subsystem: "AIQuotaStudio", category: "QuotaBridge")

extension Notification.Name {
    static let quotaDidUpdate = Notification.Name("AIQuotaDidUpdateNotification")
}

@Observable
final class QuotaBridge {
    static let shared = QuotaBridge()

    @ObservationIgnored private var timer: Timer?
    private let pollInterval: TimeInterval = 30
    /// A poll is running; the menu spins its refresh button meanwhile.
    private(set) var isCollecting = false
    /// A forced poll was requested while another one was running.
    @ObservationIgnored private var pendingForce = false

    /// No CLI runs before this moment: after wake-up the network needs time to
    /// come back, otherwise the CLI hits its request timeout.
    @ObservationIgnored private var notBefore = Date.distantPast
    private let wakeGracePeriod: TimeInterval = 20

    @ObservationIgnored private var lastFetch: [QuotaProvider: Date] = [:]

    func start() {
        observePowerEvents()
        runCollector(force: true)

        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        runCollector()
    }

    // MARK: - Sleep and wake

    /// A closed-lid laptop wakes into DarkWake for a few seconds and goes back
    /// to sleep. An `agy` started then gets frozen mid TLS handshake: half an hour
    /// later it sees expired deadlines, decides it is signed out and opens a
    /// Google sign-in tab. So CLIs only run while the display is awake, and
    /// running ones are killed before sleep.
    private func observePowerEvents() {
        let center = NSWorkspace.shared.notificationCenter

        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            CLIRunner.suspend()
        }

        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            // The regular timer checks the same moment, so it cannot slip in first.
            self.notBefore = Date().addingTimeInterval(self.wakeGracePeriod)
            CLIRunner.resume()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.wakeGracePeriod + 1) { [weak self] in
                self?.runCollector()
            }
        }
    }

    /// Whether a CLI may run now. User actions are no exception: the display
    /// is awake then anyway, and right after wake-up the network is not.
    private func canCollect() -> Bool {
        if Date() < notBefore { return false }
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            logger.debug("Skipping poll: display is asleep")
            return false
        }
        // didWake may never come if sleep was cancelled after willSleep. The
        // display is awake (DarkWake keeps it asleep), so the system is too.
        if let since = CLIRunner.suspendedSince, Date().timeIntervalSince(since) > 60 {
            logger.notice("No wake-up notification after sleep: resuming CLIs")
            CLIRunner.resume()
        }
        return true
    }

    /// Runs the due collectors on a background queue. `force` ignores the
    /// refresh interval, not the sleep rules.
    func runCollector(force: Bool = false) {
        guard canCollect() else { return }
        guard !isCollecting else {
            // The running poll may skip providers that are not due yet.
            if force { pendingForce = true }
            return
        }
        isCollecting = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }

            // Timer ticks drift by a fraction of a second; without slack a
            // 1-minute interval would wait for the next tick, 30 s later.
            let interval = Double(QuotaConfig.refreshIntervalSeconds) - 5
            let now = Date()

            // Sleep kills running CLIs and blocks new ones; a changed count means
            // this poll was cut short and its failures are not real.
            let suspensions = CLIRunner.suspensionCount
            var didRun = false
            for provider in QuotaProvider.allCases {
                if !force, let last = self.lastFetch[provider], now.timeIntervalSince(last) < interval {
                    continue
                }
                let result = Self.fetch(provider)
                guard CLIRunner.suspensionCount == suspensions else {
                    logger.notice("Poll interrupted by sleep, \(provider.rawValue) result dropped")
                    break
                }
                switch result {
                case .success(let snapshot):
                    // If the snapshot was not written, the old error still explains
                    // why the data is not getting fresher.
                    if QuotaStore.save(snapshot, provider: provider) {
                        QuotaStore.saveError(nil, provider: provider)
                    }
                case .failure(let error):
                    logger.error("\(provider.rawValue): \(error.message)")
                    QuotaStore.saveError(error, provider: provider)
                }
                // Failures wait for the interval too: otherwise a missing CLI would
                // spawn a login shell, and a broken agy its OAuth, every 30 seconds.
                // Counted from the start of the poll, so all providers stay due together.
                self.lastFetch[provider] = now
                didRun = true
            }

            DispatchQueue.main.async {
                self.isCollecting = false
                if didRun {
                    WidgetCenter.shared.reloadAllTimelines()
                }
                NotificationCenter.default.post(name: .quotaDidUpdate, object: nil)
                if self.pendingForce {
                    self.pendingForce = false
                    self.runCollector(force: true)
                }
            }
        }
    }

    private static func fetch(_ provider: QuotaProvider) -> Result<QuotaSnapshot, CollectorError> {
        switch provider {
        case .claude: return ClaudeCollector.fetch()
        case .antigravity: return AntigravityCollector.fetch()
        case .codex: return CodexCollector.fetch()
        }
    }
}
