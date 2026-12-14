import Foundation

public final class AntigravityTracker {
    public init() {}

    public struct AntigravityResult {
        public let cost: Double
        public let inputTokens: Int
        public let outputTokens: Int
        public let cacheReadTokens: Int
        public let conversationCount: Int
        public let rollingQuotaUsedPercent: Double
        public let quotaGroups: [QuotaGroup]
        public let quotaPrimaryText: String?
        public let quotaSecondaryText: String?
        public let dailyCosts: [String: Double] // YYYY-MM-DD -> Cost
        public let statusText: String
        public let isConfigured: Bool
        public let isCachedQuota: Bool
    }

    struct LanguageServerCandidate: Equatable {
        let pid: String
        let csrfToken: String
        let hintPorts: [Int]
        let isAntigravity: Bool
    }

    private final class LocalhostTLSDelegate: NSObject, URLSessionDelegate {
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let space = challenge.protectionSpace
            if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               (space.host == "127.0.0.1" || space.host == "localhost"),
               let trust = space.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }

    private static var quotaCacheURL: URL {
        return AppConfig.configDirectoryURL.appendingPathComponent("agy_quotas.json")
    }

    public func fetchUsage(config: AppConfig) async -> AntigravityResult {
        guard config.isEnabled(service: .antigravity) else {
            return AntigravityResult(cost: 0, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0,
                                     conversationCount: 0, rollingQuotaUsedPercent: 0, quotaGroups: [],
                                     quotaPrimaryText: nil, quotaSecondaryText: nil, dailyCosts: [:],
                                     statusText: "Disabled", isConfigured: false, isCachedQuota: false)
        }
        // 1. Always try to fetch live real quotas from the running Antigravity language_server
        let fetchedLiveGroups = await fetchLiveQuotaGroups()?
            .filter { !$0.name.lowercased().contains("argon") }
        let liveGroups: [QuotaGroup]
        let isCachedQuota: Bool
        if let fetchedLiveGroups, !fetchedLiveGroups.isEmpty {
            liveGroups = fetchedLiveGroups
            isCachedQuota = false
            Self.saveCachedQuotaGroups(fetchedLiveGroups)
        } else {
            liveGroups = Self.refreshCachedQuotaGroups(Self.loadCachedQuotaGroups() ?? [])
            isCachedQuota = !liveGroups.isEmpty
        }

        let brainURL: URL
        if let envBrain = ProcessInfo.processInfo.environment["ANTIGRAVITY_BRAIN_DIR"], !envBrain.isEmpty {
            brainURL = URL(fileURLWithPath: envBrain)
        } else if !config.antigravityCustomBrainPath.isEmpty {
            brainURL = URL(fileURLWithPath: config.antigravityCustomBrainPath)
        } else {
            brainURL = AppConfig.realHomeDirectory.appendingPathComponent(".gemini/antigravity/brain")
        }

        let fileManager = FileManager.default
        var totalInput = 0
        var totalOutput = 0
        var totalCache = 0
        var activeConversations = 0
        var dailyCosts: [String: Double] = [:]

        let now = Date()
        let rollingWindowSeconds: TimeInterval = 5.0 * 3600.0
        let windowStart = now.addingTimeInterval(-rollingWindowSeconds)
        var rollingWeightedUnits: Double = 0.0

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackIsoFormatter = ISO8601DateFormatter()
        fallbackIsoFormatter.formatOptions = [.withInternetDateTime]

        let dayKeyFormatter = DateFormatter()
        dayKeyFormatter.dateFormat = "yyyy-MM-dd"

        let isEnt = config.isEnterprise(service: .antigravity)
        let cycleStart = isEnt ? BillingCycle.period(resetDay: config.antigravityBillingResetDay).start : windowStart
        let cycleEnd = now

        if config.antigravityScanBrainDir && fileManager.fileExists(atPath: brainURL.path) {
            do {
                let items = try fileManager.contentsOfDirectory(at: brainURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])

                for item in items {
                    var isDir: ObjCBool = false
                    guard fileManager.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue else {
                        continue
                    }

                    let transcriptURL = item.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    guard fileManager.fileExists(atPath: transcriptURL.path) else {
                        continue
                    }

                    var conversationHadActivity = false

                    if let data = try? Data(contentsOf: transcriptURL),
                       let contentString = String(data: data, encoding: .utf8) {
                        let lines = contentString.components(separatedBy: "\n")
                        for line in lines {
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            guard let lineData = trimmed.data(using: .utf8),
                                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                                continue
                            }

                            if let dateStr = json["created_at"] as? String {
                                let date = isoFormatter.date(from: dateStr) ?? fallbackIsoFormatter.date(from: dateStr)
                                if let date = date, date <= cycleEnd {
                                    let inp = json["input_tokens"] as? Int ?? 0
                                    let out = json["output_tokens"] as? Int ?? 0
                                    let cache = json["cache_read_tokens"] as? Int ?? 0

                                    if date >= windowStart, (json["type"] as? String) == "PLANNER_RESPONSE" {
                                        let age = now.timeIntervalSince(date)
                                        let decayFactor = max(0.0, 1.0 - (age / rollingWindowSeconds))
                                        let nonCachedIn = max(0, inp - cache)
                                        let stepUnits = (Double(nonCachedIn) * 0.1) + Double(out)
                                        rollingWeightedUnits += stepUnits * decayFactor
                                    }

                                    if date >= cycleStart {
                                        conversationHadActivity = true
                                        totalInput += inp
                                        totalOutput += out
                                        totalCache += cache

                                        let stepCost = (Double(inp) * 0.0000005) + (Double(out) * 0.000002)
                                        let dayKey = dayKeyFormatter.string(from: date)
                                        dailyCosts[dayKey, default: 0.0] += stepCost
                                    }
                                }
                            }
                        }
                    }

                    if conversationHadActivity {
                        activeConversations += 1
                    }
                }
            } catch {
                // Ignore directory scan errors
            }
        }

        let totalCost = (Double(totalInput) * 0.0000005) + (Double(totalOutput) * 0.000002)

        // If we have real live quota groups from Antigravity language_server, use them!
        if !liveGroups.isEmpty && !isEnt {
            let summary = Self.summarizeQuotaGroups(liveGroups)

            return AntigravityResult(
                cost: 0.0,
                inputTokens: totalInput,
                outputTokens: totalOutput,
                cacheReadTokens: totalCache,
                conversationCount: activeConversations,
                rollingQuotaUsedPercent: summary.usedPercent,
                quotaGroups: liveGroups,
                quotaPrimaryText: summary.primaryText,
                quotaSecondaryText: summary.secondaryText,
                dailyCosts: [:],
                statusText: summary.statusText,
                isConfigured: true,
                isCachedQuota: isCachedQuota
            )
        }

        let rollingCapacity: Double = 750_000.0
        let rollingUsedPct = min(100.0, max(0.0, (rollingWeightedUnits / rollingCapacity) * 100.0))

        let formattedTokens = formatTokens(totalInput + totalOutput)
        let status = isEnt
            ? "Cycle starting on \(config.antigravityBillingResetDay) • \(activeConversations) sessions • \(formattedTokens) tokens"
            : "Quota-based plan • \(activeConversations) active session\(activeConversations > 1 ? "s" : "") (5h)"

        return AntigravityResult(
            cost: isEnt ? totalCost : 0.0,
            inputTokens: totalInput,
            outputTokens: totalOutput,
            cacheReadTokens: totalCache,
            conversationCount: activeConversations,
            rollingQuotaUsedPercent: rollingUsedPct,
            quotaGroups: liveGroups,
            quotaPrimaryText: nil,
            quotaSecondaryText: nil,
            dailyCosts: isEnt ? dailyCosts : [:],
            statusText: status,
            isConfigured: true,
            isCachedQuota: isCachedQuota
        )
    }

    // MARK: - Live Antigravity Quota Fetcher (`agy usage --json` + Language Server fallback)
    static func agyCandidatePaths(
        homeDirectory: URL = AppConfig.realHomeDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var candidates: [String] = []
        if let override = environment["ANTIGRAVITY_CLI_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            candidates.append(override)
        }
        candidates.append(homeDirectory.appendingPathComponent(".local/bin/agy").path)
        candidates.append(homeDirectory.appendingPathComponent(".antigravity/antigravity/bin/agy").path)
        candidates.append("/opt/homebrew/bin/agy")
        candidates.append("/usr/local/bin/agy")
        candidates.append("/Applications/Antigravity.app/Contents/Resources/app/bin/agy")
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("agy").path)
            }
        }
        var unique: [String] = []
        for path in candidates where !unique.contains(path) {
            unique.append(path)
        }
        return unique
    }

    static func resolveAgyCLIPath(
        candidates: [String]? = nil,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let paths = candidates ?? agyCandidatePaths()
        return paths.first { isExecutable($0) }
    }

    private func fetchLiveQuotaGroups() async -> [QuotaGroup]? {
        if let cliGroups = await fetchViaAgyCLI(), !cliGroups.isEmpty {
            return cliGroups
        }
        return await fetchViaLanguageServer()
    }

    private func fetchViaAgyCLI() async -> [QuotaGroup]? {
        guard let agyPath = Self.resolveAgyCLIPath() else {
            return nil
        }

        let homePath = AppConfig.realHomeDirectory.path
        return await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: agyPath)
            proc.arguments = ["usage", "--json"]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = homePath
            proc.environment = env

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice

            let timeoutWork = DispatchWorkItem {
                if proc.isRunning {
                    proc.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10.0, execute: timeoutWork)
            defer { timeoutWork.cancel() }

            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0, !data.isEmpty else {
                    return nil
                }
                return Self.parseQuotaSummaryJSON(data)
            } catch {
                return nil
            }
        }.value
    }

    private func fetchViaLanguageServer() async -> [QuotaGroup]? {
        let servers = findRunningLanguageServers()
        guard !servers.isEmpty else {
            return nil
        }

        let session = URLSession(configuration: .ephemeral, delegate: LocalhostTLSDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        for serverInfo in servers {
            for port in serverInfo.ports {
                for scheme in ["http", "https"] {
                    guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else {
                        continue
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 2.0
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
                    request.setValue(serverInfo.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
                    request.httpBody = Data("{}".utf8)

                    do {
                        let (data, response) = try await session.data(for: request)
                        guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
                            continue
                        }
                        if let groups = Self.parseQuotaSummaryJSON(data) {
                            return groups
                        }
                    } catch {
                        continue
                    }
                }
            }
        }
        return nil
    }

    private func findRunningLanguageServers() -> [(csrfToken: String, ports: [Int])] {
        // Pass -Aww so macOS ps does not truncate long command lines to 80 columns when stdout has no TTY.
        let psOut = runCommand("/bin/ps", arguments: ["-Aww", "-o", "pid=,command="])
        let candidates = Self.parseLanguageServerCandidates(psOutput: psOut)

        var servers: [(csrfToken: String, ports: [Int])] = []
        for candidate in candidates {
            let lsofOut = runCommand("/usr/sbin/lsof", arguments: ["-nP", "-a", "-p", candidate.pid, "-iTCP", "-sTCP:LISTEN"])
            let lsofPorts = Self.parseListeningPorts(lsofOutput: lsofOut)
            var mergedPorts: [Int] = []
            for port in candidate.hintPorts + lsofPorts where !mergedPorts.contains(port) {
                mergedPorts.append(port)
            }
            if !mergedPorts.isEmpty {
                servers.append((candidate.csrfToken, mergedPorts))
            }
        }
        return servers
    }

    static func parseLanguageServerCandidates(psOutput: String) -> [LanguageServerCandidate] {
        var candidates: [LanguageServerCandidate] = []
        for rawLine in psOutput.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.contains("language_server"), line.contains("--csrf_token") else {
                continue
            }

            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let firstPart = parts.first else { continue }
            let pid = String(firstPart)
            guard !pid.isEmpty, pid.allSatisfy(\.isNumber) else { continue }

            guard let csrf = firstCapture(in: line, pattern: #"--csrf_token(?:=|\s+)([^\s"']+)"#), !csrf.isEmpty else {
                continue
            }

            var hintPorts: [Int] = []
            for portPattern in [#"--http_server_port(?:=|\s+)(\d+)"#, #"--https_server_port(?:=|\s+)(\d+)"#] {
                if let portStr = firstCapture(in: line, pattern: portPattern),
                   let port = Int(portStr),
                   port > 0,
                   !hintPorts.contains(port) {
                    hintPorts.append(port)
                }
            }

            let isAntigravity = line.lowercased().contains("antigravity")
            candidates.append(LanguageServerCandidate(
                pid: pid,
                csrfToken: csrf,
                hintPorts: hintPorts,
                isAntigravity: isAntigravity
            ))
        }

        // Prioritize Antigravity's own language_server before other Codeium-based servers.
        return candidates.enumerated().sorted { lhs, rhs in
            if lhs.element.isAntigravity != rhs.element.isAntigravity {
                return lhs.element.isAntigravity
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func parseListeningPorts(lsofOutput: String) -> [Int] {
        var ports: [Int] = []
        for lsofLine in lsofOutput.components(separatedBy: "\n") {
            guard lsofLine.localizedCaseInsensitiveContains("LISTEN") else { continue }
            if let portStr = firstCapture(in: lsofLine, pattern: #"(?:127\.0\.0\.1|\[::1\]|\*|localhost):(\d+)"#),
               let port = Int(portStr),
               port > 0,
               !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    static func summarizeQuotaGroups(_ groups: [QuotaGroup]) -> (primaryText: String, secondaryText: String, statusText: String, usedPercent: Double) {
        let filtered = groups.filter { !$0.name.lowercased().contains("argon") }
        let geminiGroup = filtered.first { $0.name.lowercased().contains("gemini") }
        let claudeGroup = filtered.first { $0.name.lowercased().contains("claude") }

        let gem5h = Int((geminiGroup?.fiveHourRemaining ?? geminiGroup?.weeklyRemaining ?? 100.0).rounded())
        let gem7d = Int((geminiGroup?.weeklyRemaining ?? geminiGroup?.fiveHourRemaining ?? 100.0).rounded())
        let claude5h = Int((claudeGroup?.fiveHourRemaining ?? claudeGroup?.weeklyRemaining ?? 0.0).rounded())
        let claude7d = Int((claudeGroup?.weeklyRemaining ?? claudeGroup?.fiveHourRemaining ?? 0.0).rounded())

        let primaryText = "Gemini: \(gem5h)% (5h) • \(gem7d)% (7d)"
        let secondaryText = "Claude/GPT: \(claude5h)% (5h) • \(claude7d)% (7d)"
        let statusText: String
        if claudeGroup != nil {
            statusText = "Gemini: \(gem7d)% (7d) / \(gem5h)% (5h) • Claude/GPT: \(claude7d)% (7d) / \(claude5h)% (5h)"
        } else {
            statusText = "Gemini: \(gem7d)% (7d) / \(gem5h)% (5h)"
        }

        let mainRemaining: Double
        if geminiGroup != nil {
            mainRemaining = Double(min(gem5h, gem7d))
        } else {
            let allRemaining = filtered.flatMap { [$0.fiveHourRemaining, $0.weeklyRemaining] }.compactMap { $0 }
            mainRemaining = allRemaining.min() ?? 100.0
        }
        let usedPercent = max(0.0, min(100.0, 100.0 - mainRemaining))
        return (primaryText, secondaryText, statusText, usedPercent)
    }

    static func refreshCachedQuotaGroups(_ groups: [QuotaGroup], now: Date = Date()) -> [QuotaGroup] {
        groups
            .filter { !$0.name.lowercased().contains("argon") }
            .map { group in
                var updated = group
                updated.weeklyResetText = group.weeklyResetAt.flatMap { formatResetTime(until: $0, now: now) }
                updated.fiveHourResetText = group.fiveHourResetAt.flatMap { formatResetTime(until: $0, now: now) }
                return updated
            }
    }

    static func parseQuotaSummaryJSON(_ data: Data, now: Date = Date()) -> [QuotaGroup]? {
        let parsedObject: Any?
        if let direct = try? JSONSerialization.jsonObject(with: data) {
            parsedObject = direct
        } else if let start = data.firstIndex(of: 0x7B),
                  let end = data.lastIndex(of: 0x7D),
                  start <= end {
            parsedObject = try? JSONSerialization.jsonObject(with: Data(data[start...end]))
        } else {
            parsedObject = nil
        }
        guard let root = parsedObject as? [String: Any] else {
            return nil
        }

        let rawGroups: [[String: Any]]?
        if let command = root["command"] as? [String: Any],
           let commandData = command["data"] as? [String: Any],
           let cliGroups = commandData["groups"] as? [[String: Any]] {
            rawGroups = cliGroups
        } else if let dataObj = root["data"] as? [String: Any],
                  let dataGroups = dataObj["groups"] as? [[String: Any]] {
            rawGroups = dataGroups
        } else if let response = root["response"] as? [String: Any],
                  let nested = response["groups"] as? [[String: Any]] {
            rawGroups = nested
        } else if let topLevel = root["groups"] as? [[String: Any]] {
            rawGroups = topLevel
        } else {
            rawGroups = nil
        }
        guard let rawGroups else {
            return nil
        }

        var result: [QuotaGroup] = []
        for g in rawGroups {
            let rawName = (g["displayName"] as? String)
                ?? (g["display_name"] as? String)
                ?? (g["name"] as? String)
                ?? "Models"
            if rawName.lowercased().contains("argon") {
                continue
            }
            let cleanName: String
            if rawName.lowercased().contains("gemini models") {
                cleanName = "Gemini"
            } else if rawName.lowercased().contains("claude") {
                cleanName = "Claude & GPT"
            } else {
                cleanName = rawName
            }

            let buckets = (g["buckets"] as? [[String: Any]]) ?? []
            var weeklyPct: Double? = nil
            var weeklyReset: String? = nil
            var weeklyResetAt: Date? = nil
            var fiveHourPct: Double? = nil
            var fiveHourReset: String? = nil
            var fiveHourResetAt: Date? = nil

            for b in buckets {
                let window = ((b["window"] as? String) ?? "").lowercased()
                let bucketId = ((b["bucketId"] as? String)
                    ?? (b["bucket_id"] as? String)
                    ?? (b["id"] as? String)
                    ?? "").lowercased()
                let bucketDisplayName = ((b["displayName"] as? String)
                    ?? (b["display_name"] as? String)
                    ?? (b["name"] as? String)
                    ?? "").lowercased()
                let fracNumber = (b["remainingFraction"] as? NSNumber) ?? (b["remaining_fraction"] as? NSNumber)
                let frac = fracNumber?.doubleValue ?? 0.0
                let pct = max(0.0, min(100.0, (frac * 100.0).rounded()))
                let resetTimeString = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
                let resetDate = parseISODate(resetTimeString)
                let resetCountdown = resetDate.flatMap { formatResetTime(until: $0, now: now) }

                if window == "weekly" || window == "7d" || bucketId.contains("weekly") || bucketDisplayName.contains("weekly") {
                    weeklyPct = pct
                    weeklyReset = resetCountdown
                    weeklyResetAt = resetDate
                } else if window == "5h" || window == "five_hour" || bucketId.contains("5h") || bucketDisplayName.contains("5h") || bucketDisplayName.contains("five hour") {
                    fiveHourPct = pct
                    fiveHourReset = resetCountdown
                    fiveHourResetAt = resetDate
                }
            }

            result.append(QuotaGroup(
                name: cleanName,
                weeklyRemaining: weeklyPct,
                weeklyResetText: weeklyReset,
                weeklyResetAt: weeklyResetAt,
                fiveHourRemaining: fiveHourPct,
                fiveHourResetText: fiveHourReset,
                fiveHourResetAt: fiveHourResetAt
            ))
        }

        return result.isEmpty ? nil : result
    }

    private static func parseISODate(_ isoString: String?) -> Date? {
        guard let isoString else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallback = ISO8601DateFormatter()
        fallback.formatOptions = [.withInternetDateTime]
        return iso.date(from: isoString) ?? fallback.date(from: isoString)
    }

    private static func formatResetTime(until resetDate: Date, now: Date = Date()) -> String? {
        let diff = Int(resetDate.timeIntervalSince(now))
        guard diff > 0 else { return nil }
        let days = diff / 86400
        let hours = (diff % 86400) / 3600
        let minutes = (diff % 3600) / 60

        if days > 0 {
            return "\(days)d \(hours)h"
        } else if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }

    private func runCommand(_ path: String, arguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private static func saveCachedQuotaGroups(_ groups: [QuotaGroup]) {
        try? FileManager.default.createDirectory(at: AppConfig.configDirectoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(groups) {
            try? data.write(to: quotaCacheURL, options: .atomic)
        }
    }

    private static func loadCachedQuotaGroups() -> [QuotaGroup]? {
        guard let data = try? Data(contentsOf: quotaCacheURL),
              let groups = try? JSONDecoder().decode([QuotaGroup].self, from: data) else {
            return nil
        }
        return groups.filter { !$0.name.lowercased().contains("argon") }
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.0fk", Double(count) / 1_000.0)
        } else {
            return "\(count)"
        }
    }
}
