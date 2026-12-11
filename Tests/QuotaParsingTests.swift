// Run from the repository root:
// swiftc Shared/*.swift Tests/QuotaParsingTests.swift -o /tmp/quota-tests && /tmp/quota-tests

import Foundation

@main
enum QuotaParsingTests {
    static func main() throws {
        let current = """
        Current session: 8% used · 11m of 5h · resets Dec 12 at 4:50am (Europe/Moscow)
        Current week (Fable): 24% used · resets Dec 14 at 6pm (Europe/Moscow)
        Current week (all models): 15% used · day 3 of 7 · resets Dec 16 at 5am (Europe/Moscow)
        """
        let json = try JSONEncoder().encode(["result": current])
        let claude = ClaudeCollector.parse(String(decoding: json, as: UTF8.self))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "MM-dd HH:mm"
        precondition(claude?.fiveHour?.usedPercentage == 8)
        precondition(claude?.fiveHour?.resetsAt.map(formatter.string) == "12-12 01:50")
        precondition(claude?.sevenDay?.usedPercentage == 15)
        precondition(claude?.sevenDay?.resetsAt.map(formatter.string) == "12-16 02:00")

        let legacy = ClaudeCollector.parse("""
        Current session: 0% used
        Current week: 15.5% used · resets Dec 16 at 5am (Europe/Moscow)
        """)
        precondition(legacy?.fiveHour?.usedPercentage == 0)
        precondition(legacy?.fiveHour?.resetsAt == nil)
        precondition(legacy?.sevenDay?.usedPercentage == 15.5)
        precondition(legacy?.sevenDay?.resetsAt == claude?.sevenDay?.resetsAt)

        let agy = AntigravityCollector.parse("""
        Gemini Models\tWeekly Limit Remaining\t78%\t2026-12-15T13:30:10Z
        Claude and GPT models\tWeekly Limit Remaining\t100%\t
        Claude and GPT models\tFive Hour Limit Remaining\t91%\t2026-12-12T02:15:06Z
        """)
        let now = ISO8601DateFormatter().date(from: "2026-12-12T00:00:00Z")!
        let week = agy?.sevenDayClaudeGpt?.status(now: now)
        let session = agy?.fiveHourClaudeGpt?.status(now: now)
        precondition(week?.usedPercent == 0 && week?.resetsAt == nil)
        precondition(week?.resetNote == L10n.tr("window not started"))
        precondition(session?.usedPercent == 9 && session?.resetNote == nil)
        precondition(session?.resetsAt == now.addingTimeInterval(8106))
        print("Quota parsing tests passed")
    }
}
