import XCTest
@testable import AIBudgetBar

final class CursorTrackerTests: XCTestCase {
    private func makeJWT(payload: [String: Any]) throws -> String {
        let headerData = try JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"])
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(base64URL(headerData)).\(base64URL(payloadData)).sig"
    }

    func testExpiredAndValidJWTDetection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredJWT = try makeJWT(payload: ["exp": now.timeIntervalSince1970 - 60])
        let validJWT = try makeJWT(payload: ["exp": now.timeIntervalSince1970 + 3600])

        XCTAssertTrue(CursorTracker.isJWTExpired(expiredJWT, now: now))
        XCTAssertTrue(CursorTracker.isJWTExpired("user_123%3A%3A\(expiredJWT)", now: now))
        XCTAssertFalse(CursorTracker.isJWTExpired(validJWT, now: now))
        XCTAssertFalse(CursorTracker.isJWTExpired("user_123%3A%3A\(validJWT)", now: now))
        XCTAssertFalse(CursorTracker.isJWTExpired("opaque-non-jwt-token", now: now))
    }

    func testClassifyResponseDetectsLoginRedirectsAndHTML() {
        XCTAssertEqual(CursorTracker.classifyResponse(statusCode: 302, contentType: "text/html", body: ""), "Cursor cookie expired")
        XCTAssertEqual(CursorTracker.classifyResponse(statusCode: 401, contentType: "application/json", body: "{}"), "Cursor cookie expired (401)")
        XCTAssertEqual(CursorTracker.classifyResponse(statusCode: 403, contentType: "application/json", body: "{}"), "Cursor cookie expired (403)")
        XCTAssertEqual(CursorTracker.classifyResponse(statusCode: 200, contentType: "text/html; charset=utf-8", body: "<html><body>Sign in</body></html>"), "Cursor cookie expired")
        XCTAssertEqual(CursorTracker.classifyResponse(statusCode: 200, contentType: nil, body: "  <!DOCTYPE html><html></html>"), "Cursor cookie expired")
        XCTAssertNil(CursorTracker.classifyResponse(statusCode: 200, contentType: "text/csv", body: "Date,Cost\n2026-12-01T10:00:00Z,1.25\n"))
    }

    func testSumCostsHandlesBOMAndCostHeaderVariants() {
        let bomCSV = "\u{FEFF}Date,Model,Cost\n2026-12-01T10:00:00Z,claude-4,$1.50\n2026-12-01T11:00:00Z,gpt-5,-\n2026-12-01T12:00:00Z,cursor,Free\n2026-12-01T13:00:00Z,cursor,Included\n"
        let bomParsed = CursorTracker.sumCosts(csv: bomCSV)
        XCTAssertNotNil(bomParsed)
        XCTAssertEqual(bomParsed?.total ?? -1, 1.50, accuracy: 0.0001)
        XCTAssertEqual(bomParsed?.count, 4)

        let variantCSV = "Timestamp,Model,Cost (USD)\n2026-12-02T09:00:00Z,claude-4,2.75\n2026-12-02T10:00:00Z,claude-4,$0.25\n"
        let variantParsed = CursorTracker.sumCosts(csv: variantCSV)
        XCTAssertNotNil(variantParsed)
        XCTAssertEqual(variantParsed?.total ?? -1, 3.00, accuracy: 0.0001)
        XCTAssertEqual(variantParsed?.count, 2)

        XCTAssertNil(CursorTracker.sumCosts(csv: "<!DOCTYPE html><html><body>Login</body></html>"))
    }
}
