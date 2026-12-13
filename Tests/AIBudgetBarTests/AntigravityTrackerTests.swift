import XCTest
@testable import AIBudgetBar

final class AntigravityTrackerTests: XCTestCase {
    func testParseQuotaSummaryFiltersArgon() throws {
        let payload: [String: Any] = [
            "response": [
                "groups": [
                    [
                        "displayName": "Gemini Models",
                        "buckets": [
                            ["window": "weekly", "remainingFraction": 0.92],
                            ["window": "5h", "remainingFraction": 0.85]
                        ]
                    ],
                    [
                        "displayName": "Claude & GPT",
                        "buckets": [
                            ["window": "weekly", "remainingFraction": 0.70],
                            ["window": "5h", "remainingFraction": 0.60]
                        ]
                    ],
                    [
                        "displayName": "Gemini 4 Argon",
                        "buckets": [
                            ["window": "weekly", "remainingFraction": 0.40]
                        ]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let groups = AntigravityTracker.parseQuotaSummaryJSON(data)

        XCTAssertEqual(groups?.map(\.name), ["Gemini", "Claude & GPT"])
        XCTAssertEqual(groups?.first?.weeklyRemaining, 92)
        XCTAssertEqual(groups?.first?.fiveHourRemaining, 85)
    }

    func testSummarizeQuotaGroupsExcludesArgonAndUsesGeminiRemaining() {
        let groups = [
            QuotaGroup(name: "Gemini", weeklyRemaining: 90, fiveHourRemaining: 82),
            QuotaGroup(name: "Claude & GPT", weeklyRemaining: 75, fiveHourRemaining: 50),
            QuotaGroup(name: "Gemini 4 Argon", weeklyRemaining: 10)
        ]

        let summary = AntigravityTracker.summarizeQuotaGroups(groups)

        XCTAssertFalse(summary.primaryText.localizedCaseInsensitiveContains("argon"))
        XCTAssertFalse(summary.secondaryText.localizedCaseInsensitiveContains("argon"))
        XCTAssertFalse(summary.statusText.localizedCaseInsensitiveContains("argon"))
        XCTAssertEqual(summary.primaryText, "Gemini: 82% (5h) • 90% (7d)")
        XCTAssertEqual(summary.secondaryText, "Claude/GPT: 50% (5h) • 75% (7d)")
        XCTAssertEqual(summary.statusText, "Gemini: 90% (7d) / 82% (5h) • Claude/GPT: 75% (7d) / 50% (5h)")
        XCTAssertEqual(summary.usedPercent, 18.0, accuracy: 0.0001)
    }
}
