import Foundation

/// Fetches Cursor team usage by calling the same CSV export endpoint the dashboard
/// (and `cursor_usage_total.py`) uses, then sums the "Cost" column for the current cycle.
public final class CursorTracker {
    public init() {}

    public struct CursorResult {
        public let cost: Double
        public let requestCount: Int
        public let requestLimit: Int?
        public let dailyCosts: [String: Double]
        public let statusText: String
        public let isConfigured: Bool
        public let isOrgManaged: Bool
        public let orgBadge: String?
        public let isError: Bool
    }

    /// The export endpoint is slow (≈40 s observed), so use a generous timeout.
    private static let exportTimeout: TimeInterval = 120

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public func fetchUsage(config: AppConfig) async -> CursorResult {
        guard config.isEnabled(service: .cursor) else {
            return CursorResult(cost: 0, requestCount: 0, requestLimit: nil, dailyCosts: [:],
                                statusText: "Disabled", isConfigured: false, isOrgManaged: false,
                                orgBadge: nil, isError: false)
        }
        let token = config.cursorSessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return CursorResult(
                cost: 0, requestCount: 0, requestLimit: nil, dailyCosts: [:],
                statusText: "WorkosCursorSessionToken cookie required",
                isConfigured: false, isOrgManaged: false, orgBadge: nil, isError: false
            )
        }
        return await fetchViaCsvExport(config: config, token: token)
    }

    private func fetchViaCsvExport(config: AppConfig, token: String) async -> CursorResult {
        if Self.isJWTExpired(token) {
            return errorResult("Cursor cookie expired")
        }

        let teamId = extractTeamId(from: token) ?? config.cursorTeamId
        let cycle = BillingCycle.period(resetDay: config.cursorBillingResetDay)

        // Same window as the Python script: cycle start 00:00 UTC -> end of today UTC.
        let cal = BillingCycle.utcCalendar
        let endOfToday = cal.date(byAdding: DateComponents(day: 1, second: -1), to: cal.startOfDay(for: Date())) ?? Date()

        let startMs = Int64(cycle.start.timeIntervalSince1970 * 1000)
        let endMs = Int64(endOfToday.timeIntervalSince1970 * 1000)

        let urlString = "https://cursor.com/api/dashboard/export-usage-events-csv"
            + "?teamId=\(teamId)&isEnterprise=false&startDate=\(startMs)&endDate=\(endMs)&strategy=tokens"
        guard let url = URL(string: urlString) else {
            return errorResult("Invalid export URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.exportTimeout
        request.setValue("WorkosCursorSessionToken=\(token)", forHTTPHeaderField: "Cookie")
        request.setValue("text/csv", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirectDelegate())
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? -1
            let contentType = http?.value(forHTTPHeaderField: "Content-Type")
            let csvText = String(data: data, encoding: .utf8)

            if let responseError = Self.classifyResponse(statusCode: status, contentType: contentType, body: csvText) {
                return errorResult(responseError)
            }
            guard let csvText, let parsed = Self.sumCosts(csv: csvText) else {
                return errorResult("Unexpected CSV format")
            }

            return CursorResult(
                cost: parsed.total,
                requestCount: parsed.count,
                requestLimit: nil,
                dailyCosts: parsed.daily,
                statusText: "\(parsed.count) requests this cycle",
                isConfigured: true,
                isOrgManaged: true,
                orgBadge: "Team",
                isError: false
            )
        } catch {
            return errorResult("Network: \(error.localizedDescription)")
        }
    }

    static func classifyResponse(statusCode: Int, contentType: String?, body: String?) -> String? {
        if statusCode == 401 || statusCode == 403 {
            return "Cursor cookie expired (\(statusCode))"
        }
        if (300...399).contains(statusCode) {
            return "Cursor cookie expired"
        }
        guard (200...299).contains(statusCode) else {
            return "Cursor export unavailable (\(statusCode))"
        }
        if let contentType, contentType.lowercased().contains("text/html") {
            return "Cursor cookie expired"
        }
        guard let body else {
            return "Cursor export unavailable (\(statusCode))"
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("<!") || trimmed.hasPrefix("<html") {
            return "Cursor cookie expired"
        }
        return nil
    }

    // MARK: - CSV

    /// Sums the "Cost" column ("-" / "Free" count as 0) and groups costs per local day.
    static func sumCosts(csv: String) -> (total: Double, count: Int, daily: [String: Double])? {
        let cleanCsv = csv.hasPrefix("\u{FEFF}") ? String(csv.dropFirst()) : csv
        let rows = parseCSV(cleanCsv)
        guard let header = rows.first else { return nil }

        let normalizedHeader = header.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let costIdx = normalizedHeader.firstIndex(of: "cost")
            ?? normalizedHeader.firstIndex(where: { ["cost (usd)", "cost ($)", "total cost", "on-demand cost"].contains($0) })
        guard let costIdx else {
            return nil
        }
        let dateIdx = normalizedHeader.firstIndex(of: "date") ?? normalizedHeader.firstIndex(of: "timestamp")

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()
        let dayKey = DateFormatter()
        dayKey.dateFormat = "yyyy-MM-dd"

        var total = 0.0
        var count = 0
        var daily: [String: Double] = [:]

        for row in rows.dropFirst() where row.count > costIdx {
            if row.count == 1 && row[0].isEmpty { continue }
            count += 1
            let raw = row[costIdx]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "$", with: "")
                .replacingOccurrences(of: ",", with: "")
            guard let value = Double(raw) else { continue }
            total += value

            if let dateIdx, row.count > dateIdx {
                let ds = row[dateIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                if let d = iso.date(from: ds) ?? isoNoFrac.date(from: ds) {
                    daily[dayKey.string(from: d), default: 0] += value
                }
            }
        }
        return (total, count, daily)
    }

    /// Minimal RFC 4180 parser (handles quoted fields, embedded commas, escaped quotes, CRLF).
    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        let scalars = Array(text.unicodeScalars)
        var i = 0

        while i < scalars.count {
            let c = scalars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < scalars.count && scalars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(c)
                }
            } else {
                switch c {
                case "\"":
                    inQuotes = true
                case ",":
                    row.append(String(field))
                    field = String.UnicodeScalarView()
                case "\r", "\n":
                    if c == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" { i += 1 }
                    row.append(String(field))
                    field = String.UnicodeScalarView()
                    rows.append(row)
                    row = []
                default:
                    field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(String(field))
            rows.append(row)
        }
        return rows
    }

    // MARK: - Helpers

    static func jwtPayload(from token: String) -> [String: Any]? {
        let decoded = token.removingPercentEncoding ?? token
        let jwtPart: String
        if let separatorRange = decoded.range(of: "::", options: .backwards) {
            jwtPart = String(decoded[separatorRange.upperBound...])
        } else {
            jwtPart = decoded
        }
        let parts = jwtPart.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    static func isJWTExpired(_ token: String, now: Date = Date()) -> Bool {
        guard let json = jwtPayload(from: token) else { return false }
        let exp: Double?
        if let d = json["exp"] as? Double {
            exp = d
        } else if let i = json["exp"] as? Int {
            exp = Double(i)
        } else if let n = json["exp"] as? NSNumber {
            exp = n.doubleValue
        } else {
            exp = nil
        }
        guard let exp else { return false }
        return now.timeIntervalSince1970 >= exp
    }

    private func extractTeamId(from token: String) -> String? {
        guard let json = Self.jwtPayload(from: token),
              let targeting = json["cursorTargeting"] as? [String: Any],
              let tid = targeting["teamId"] else {
            return nil
        }
        return "\(tid)"
    }

    private func errorResult(_ message: String) -> CursorResult {
        return CursorResult(
            cost: 0, requestCount: 0, requestLimit: nil, dailyCosts: [:],
            statusText: message,
            isConfigured: true, isOrgManaged: true, orgBadge: "Team", isError: true
        )
    }
}
