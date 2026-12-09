//
//  QuotaTimeline.swift
//  AIQuotaWidget
//

import Foundation
import WidgetKit

enum QuotaTimeline {
    /// How often the system should re-read the cache file. The app also
    /// reloads the timelines after every poll.
    static let reloadInterval: TimeInterval = 5 * 60
    /// Step of the "ticking" entries: the countdown advances without reloading data.
    static let tickInterval: TimeInterval = 60
    /// How far ahead the entries go. `.after` is only a wish: WidgetKit may
    /// reload much later, and without entries the countdown would freeze.
    static let span: TimeInterval = 60 * 60

    static func build(for provider: QuotaProvider, now: Date = Date()) -> Timeline<QuotaEntry> {
        let result = QuotaStore.load(provider, now: now)
        let error = QuotaStore.loadError(provider)

        // The same snapshot with different dates: until WidgetKit wakes us up
        // for fresh data, countdowns keep moving, reset windows drop to 0% and
        // old data gets its "stale" mark.
        let entries = (0..<Int(span / tickInterval)).map { step in
            let date = now.addingTimeInterval(Double(step) * tickInterval)
            return QuotaEntry(date: date, result: result.at(date), error: error)
        }

        return Timeline(
            entries: entries,
            policy: .after(now.addingTimeInterval(reloadInterval))
        )
    }
}
