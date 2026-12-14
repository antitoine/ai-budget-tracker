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

    func testParseLanguageServerCandidatesHandlesWideLinesEqualsFlagAndPrioritization() {
        let psOutput = """
          101 /Applications/Windsurf.app/Contents/MacOS/language_server_macos_arm --enable_lsp --http_server_port 51001 --csrf_token=windsurf-token-123
          202 /Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm --cloud_code_endpoint https://daily-cloudcode-pa.googleapis.com --https_server_port 52002 --http_server_port=52001 --csrf_token antigravity-csrf-uuid-456 --other_flag foo
          303 /usr/bin/grep language_server --csrf_token
        """
        let candidates = AntigravityTracker.parseLanguageServerCandidates(psOutput: psOutput)
        XCTAssertEqual(candidates.count, 2)

        XCTAssertEqual(candidates[0].pid, "202")
        XCTAssertEqual(candidates[0].csrfToken, "antigravity-csrf-uuid-456")
        XCTAssertEqual(candidates[0].hintPorts, [52001, 52002])
        XCTAssertTrue(candidates[0].isAntigravity)

        XCTAssertEqual(candidates[1].pid, "101")
        XCTAssertEqual(candidates[1].csrfToken, "windsurf-token-123")
        XCTAssertEqual(candidates[1].hintPorts, [51001])
        XCTAssertFalse(candidates[1].isAntigravity)
    }

    func testParseListeningPortsHandlesIPv4IPv6AndWildcard() {
        let lsofOutput = """
        COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        language_   202 user   10u  IPv4 0x1234      0t0  TCP 127.0.0.1:52001 (LISTEN)
        language_   202 user   11u  IPv6 0x5678      0t0  TCP [::1]:52002 (LISTEN)
        language_   202 user   12u  IPv4 0x9abc      0t0  TCP *:52003 (LISTEN)
        language_   202 user   13u  IPv4 0xdef0      0t0  TCP 127.0.0.1:52001 (ESTABLISHED)
        language_   202 user   14u  IPv4 0x1111      0t0  TCP 127.0.0.1:52001 (LISTEN)
        """
        let ports = AntigravityTracker.parseListeningPorts(lsofOutput: lsofOutput)
        XCTAssertEqual(ports, [52001, 52002, 52003])
    }

    func testParseQuotaSummaryHandlesTopLevelGroupsAndResetDates() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureWeekly = now.addingTimeInterval(5 * 86400 + 22 * 3600 + 120)
        let past5h = now.addingTimeInterval(-60)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let payload: [String: Any] = [
            "groups": [
                [
                    "displayName": "Gemini Models",
                    "buckets": [
                        [
                            "bucketId": "gemini-weekly",
                            "displayName": "Weekly Limit",
                            "resetTime": iso.string(from: futureWeekly),
                            "remainingFraction": 0.92
                        ],
                        [
                            "bucketId": "gemini-5h",
                            "displayName": "Five Hour Limit",
                            "resetTime": iso.string(from: past5h),
                            "remainingFraction": 1
                        ]
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: payload)
        let groups = AntigravityTracker.parseQuotaSummaryJSON(data, now: now)
        XCTAssertEqual(groups?.count, 1)
        XCTAssertEqual(groups?.first?.weeklyRemaining, 92)
        XCTAssertEqual(groups?.first?.weeklyResetText, "5d 22h")
        XCTAssertEqual(groups?.first?.weeklyResetAt, futureWeekly)
        XCTAssertEqual(groups?.first?.fiveHourRemaining, 100)
        XCTAssertNil(groups?.first?.fiveHourResetText)
        XCTAssertEqual(groups?.first?.fiveHourResetAt, past5h)
    }

    func testRefreshCachedQuotaGroupsClearsExpiredAndLegacyCountdowns() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureWeekly = now.addingTimeInterval(3 * 86400 + 4 * 3600 + 120)
        let past5h = now.addingTimeInterval(-120)

        let cached = [
            QuotaGroup(
                name: "Gemini",
                weeklyRemaining: 92,
                weeklyResetText: "6d 23h",
                weeklyResetAt: futureWeekly,
                fiveHourRemaining: 100,
                fiveHourResetText: "4h 45m",
                fiveHourResetAt: past5h
            ),
            QuotaGroup(
                name: "Claude & GPT",
                weeklyRemaining: 100,
                weeklyResetText: "6d 23h",
                weeklyResetAt: nil,
                fiveHourRemaining: 100,
                fiveHourResetText: "4h 45m",
                fiveHourResetAt: nil
            ),
            QuotaGroup(name: "Gemini 4 Argon", weeklyRemaining: 50)
        ]

        let refreshed = AntigravityTracker.refreshCachedQuotaGroups(cached, now: now)
        XCTAssertEqual(refreshed.map(\.name), ["Gemini", "Claude & GPT"])
        XCTAssertEqual(refreshed[0].weeklyResetText, "3d 4h")
        XCTAssertNil(refreshed[0].fiveHourResetText)
        XCTAssertNil(refreshed[1].weeklyResetText)
        XCTAssertNil(refreshed[1].fiveHourResetText)
    }

    func testParseAgyCLIUsageJSON() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-14T11:08:00Z")!
        let cliJSON = """
        {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\\tWeekly Limit Remaining\\t89%\\t2026-12-20T09:03:38Z\\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit.","window":"weekly","remaining_fraction":0.8899214267730713,"reset_time":"2026-12-20T09:03:38Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"You have used some of your 5-hour limit.","window":"5h","remaining_fraction":0.895280659198761,"reset_time":"2026-12-14T15:54:49Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}
        """
        let groups = AntigravityTracker.parseQuotaSummaryJSON(Data(cliJSON.utf8), now: now)
        XCTAssertEqual(groups?.map(\.name), ["Gemini", "Claude & GPT"])

        XCTAssertEqual(groups?[0].weeklyRemaining, 89)
        XCTAssertEqual(groups?[0].weeklyResetText, "5d 21h")
        XCTAssertEqual(groups?[0].fiveHourRemaining, 90)
        XCTAssertEqual(groups?[0].fiveHourResetText, "4h 46m")

        XCTAssertEqual(groups?[1].weeklyRemaining, 100)
        XCTAssertNil(groups?[1].weeklyResetText)
        XCTAssertEqual(groups?[1].fiveHourRemaining, 100)
        XCTAssertNil(groups?[1].fiveHourResetText)
    }

    func testResolveAgyCLIPathPrefersOverrideAndLocalBin() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let candidatesWithOverride = AntigravityTracker.agyCandidatePaths(
            homeDirectory: home,
            environment: ["ANTIGRAVITY_CLI_PATH": "/custom/bin/agy", "PATH": "/usr/bin:/bin"]
        )
        XCTAssertEqual(
            AntigravityTracker.resolveAgyCLIPath(candidates: candidatesWithOverride) {
                $0 == "/custom/bin/agy" || $0 == "/Users/tester/.local/bin/agy"
            },
            "/custom/bin/agy"
        )

        let defaultCandidates = AntigravityTracker.agyCandidatePaths(
            homeDirectory: home,
            environment: ["PATH": "/usr/bin:/bin"]
        )
        XCTAssertEqual(
            AntigravityTracker.resolveAgyCLIPath(candidates: defaultCandidates) {
                $0 == "/Users/tester/.local/bin/agy"
            },
            "/Users/tester/.local/bin/agy"
        )
    }
}
