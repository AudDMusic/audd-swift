// Custom-catalog endpoint tests. Spec §6.4: 904 from custom catalog flips to
// .customCatalogAccess with overridden message.
import XCTest
@testable import AudD

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers every request in the same way, and keeps what was asked.
private final class CatalogServer: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(request: URLRequest, body: String)] = []

    /// Without a `status`, there's no connection.
    init(_ body: String, status: Int? = 200) {
        MockURLProtocol.reset()
        MockURLProtocol.register { request in
            let sent = MockURLProtocol.bodyData(for: request).map { String(decoding: $0, as: UTF8.self) }
            self.lock.lock(); defer { self.lock.unlock() }
            self.asked.append((request, sent ?? ""))
            guard let status else { throw URLError(.cannotConnectToHost) }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(body.utf8))
        }
    }

    private var all: [(request: URLRequest, body: String)] {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    var requests: [String] { all.map { "\($0.request.httpMethod ?? "") \($0.request.url?.absoluteString ?? "")" } }
    var bodies: [String] { all.map(\.body) }
    var timeouts: [TimeInterval] { all.map(\.request.timeoutInterval) }
}

private func success(_ result: String) -> String {
    return #"{"status": "success", "result": \#(result)}"#
}

private func failure(_ code: Int) -> String {
    return #"{"status": "error", "error": {"error_code": \#(code), "error_message": "a reason"}}"#
}

private func makeClient() throws -> AudD {
    return try AudD(apiToken: "tk", maxRetries: 3, backoffFactor: 0.001, urlSession: mockSession())
}

private let methods = ["upload", "list", "delete"]

private func call(_ method: String, _ audd: AudD) async throws {
    switch method {
    case "upload": try await audd.customCatalog.add(audioID: 7, source: .data(Data("audio".utf8)))
    case "list": _ = try await audd.customCatalog.list()
    default: try await audd.customCatalog.delete(audioID: 7)
    }
}

/// The error of a call that has to fail.
private func errorOf(_ method: String, file: StaticString = #filePath, line: UInt = #line) async throws -> AudDError? {
    do {
        try await call(method, try makeClient())
        XCTFail("\(method): expected an error", file: file, line: line)
        return nil
    } catch let error as AudDError {
        return error
    }
}

final class CustomCatalogTests: XCTestCase {
    func testListReturnsTheSongs() async throws {
        let server = CatalogServer(success(
            #"[{"audio_id": 7, "duration_ms": 238034, "added": "2026-12-30"}, {"audio_id": 5000000000, "duration_ms": 215102}]"#
        ))
        let songs = try await makeClient().customCatalog.list()
        XCTAssertEqual(songs.map(\.audioID), [7, 5_000_000_000])
        XCTAssertEqual(songs.map(\.durationMs), [238_034, 215_102])
        XCTAssertEqual(songs.map(\.extras), [["added": AnyCodable("2026-12-30")], [:]])
        XCTAssertEqual(server.requests, ["POST https://api.audd.io/list/"])
        XCTAssertEqual(server.bodies, ["api_token=tk"])
    }

    func testListIsEmptyWithoutAList() async throws {
        for result in ["[]", "null", #""nothing""#, "7", "{}"] {
            _ = CatalogServer(success(result))
            let songs = try await makeClient().customCatalog.list()
            XCTAssertEqual(songs, [], result)
        }
    }

    func testListNeverFailsOverAnOddEntry() async throws {
        _ = CatalogServer(success(
            #"[{"audio_id": "7", "duration_ms": "238034"}, "?", null, [], {"audio_id": 8, "duration_ms": {}}]"#
        ))
        let songs = try await makeClient().customCatalog.list()
        XCTAssertEqual(songs.map(\.audioID), [7, 8])
        XCTAssertEqual(songs.map(\.durationMs), [238_034, nil])
    }

    func testDeleteSendsTheID() async throws {
        let server = CatalogServer(success("null"))
        try await makeClient().customCatalog.delete(audioID: 5_000_000_000)
        XCTAssertEqual(server.requests, ["POST https://api.audd.io/delete/"])
        XCTAssertEqual(server.bodies.map { Set($0.split(separator: "&")) }, [["api_token=tk", "audio_id=5000000000"]])
    }

    /// A list is sent again like every read, a deletion only if nothing was
    /// sent, and an upload never.
    func testWhatIsSentAgain() async throws {
        for (method, afterA502, withoutAConnection) in [("upload", 1, 1), ("list", 3, 3), ("delete", 1, 3)] {
            var server = CatalogServer("<html></html>", status: 502)
            var error = try await errorOf(method)
            guard case .serverError(502, _, _, _) = error else { return XCTFail("\(method): \(String(describing: error))") }
            XCTAssertEqual(server.requests.count, afterA502, method)

            server = CatalogServer("", status: nil)
            error = try await errorOf(method)
            guard case .connection = error else { return XCTFail("\(method): \(String(describing: error))") }
            XCTAssertEqual(server.requests.count, withoutAConnection, method)
        }
    }

    func testEveryMethodSaysThatTheAccountHasNoAccess() async throws {
        for method in methods {
            for code in [904, 905] {
                _ = CatalogServer(failure(code))
                let error = try await errorOf(method)
                guard case .api(let detail) = error else { return XCTFail("\(method): \(String(describing: error))") }
                XCTAssertEqual(detail.kind, .customCatalogAccess, method)
                XCTAssertEqual(detail.errorCode, code, method)
                XCTAssertTrue(detail.message.contains("Using a custom catalog requires"), detail.message)
                XCTAssertTrue(detail.message.contains("api@audd.io"), detail.message)
            }
        }
    }

    func testAnUploadExplainsThatTheFileIsTooLarge() async throws {
        _ = CatalogServer("<html>413 Request Entity Too Large</html>", status: 413)
        let error = try await errorOf("upload")
        guard case .api(let detail) = error else { return XCTFail(String(describing: error)) }
        XCTAssertEqual(detail.kind, .invalidAudio)
        XCTAssertEqual(detail.httpStatus, 413)
        XCTAssertTrue(detail.message.contains("too large to upload. Pass its URL instead"), detail.message)
    }

    func testTooManyUploadsAtTheSameTime() async throws {
        _ = CatalogServer(failure(614))
        let error = try await errorOf("upload")
        guard case .api(let detail) = error else { return XCTFail(String(describing: error)) }
        XCTAssertEqual(detail.kind, .rateLimit)
    }

    /// The API can take a minute to answer, and an upload also has to get there.
    func testEveryMethodWaitsLongerThanTheServer() async throws {
        for (method, seconds) in [("upload", 300.0), ("list", 90), ("delete", 90)] {
            let server = CatalogServer(success("null"))
            try await call(method, try makeClient())
            XCTAssertEqual(server.timeouts, [seconds], method)
        }
        // On Apple's systems, a session's own limits also end a request that has more time.
        XCTAssertGreaterThanOrEqual(HTTPRequestTimeouts.catalog.connect, 300)
        XCTAssertGreaterThanOrEqual(HTTPRequestTimeouts.catalog.resource, 300)
    }

    func testANewTokenCounts() async throws {
        let server = CatalogServer(success("null"))
        let audd = try makeClient()
        try await audd.setApiToken("fresh")
        _ = try await audd.customCatalog.list()
        XCTAssertEqual(server.bodies, ["api_token=fresh"])
    }

    /// With `all=true`, a custom catalog returns a list: the first match counts.
    func testRecognizeTakesTheFirstOfSeveralMatches() async throws {
        let matches = #"[{"score": 100, "timecode": "01:03", "audio_id": 51885}, {"score": 90, "audio_id": 7}]"#
        for (result, audioID) in [(matches, 51885), ("[]", nil), (#"["?"]"#, nil), ("[null]", nil), ("[[]]", nil)] {
            _ = CatalogServer(success(result))
            let found = try await makeClient().recognize("https://x.mp3", extraParameters: ["all": "true"])
            XCTAssertEqual(found?.audioID, audioID, result)
            XCTAssertEqual(found == nil, audioID == nil, result)
        }
    }

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    func testCustomCatalogAddSuccess() async throws {
        let session = mockSession()
        let body = ["status": "success", "result": NSNull()] as [String: Any]
        let payload = try JSONSerialization.data(withJSONObject: body)
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        try await audd.customCatalog.add(audioID: 1, source: .data("audio".data(using: .utf8)!))
        await audd.close()
    }

    func testCustomCatalogAdd904RaisesCustomAccessKind() async throws {
        let session = mockSession()
        let payload = try fixtureData("error_904_enterprise_unauthorized.json")
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", maxRetries: 1, urlSession: session)
        do {
            try await audd.customCatalog.add(audioID: 1, source: .data("x".data(using: .utf8)!))
            XCTFail("expected error")
        } catch let AudDError.api(detail) {
            XCTAssertEqual(detail.kind, .customCatalogAccess)
            XCTAssertTrue(detail.message.contains("Using a custom catalog"))
            // Server message preserved at the bottom for ticket-grepping
            XCTAssertTrue(detail.message.contains("[Server message:"))
        } catch {
            XCTFail("unexpected: \(error)")
        }
        await audd.close()
    }

    /// customCatalog.add is never retried automatically. A 5xx must surface
    /// immediately as a single attempt, even when the caller configured the
    /// SDK with a higher `maxRetries`.
    func testCustomCatalogAdd5xxDoesNotRetry() async throws {
        let session = mockSession()
        let attemptsLock = NSLock()
        var attempts = 0
        MockURLProtocol.register { request in
            attemptsLock.lock()
            attempts += 1
            attemptsLock.unlock()
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, "Service Unavailable".data(using: .utf8)!)
        }
        // Caller asks for 3 retries — the .critical policy must clamp to 1.
        let audd = try AudD(apiToken: "test", maxRetries: 3, backoffFactor: 0.001, urlSession: session)
        do {
            try await audd.customCatalog.add(audioID: 1, source: .data("audio".data(using: .utf8)!))
            XCTFail("expected error")
        } catch AudDError.serverError {
            // expected — 5xx surfaces as a server error after a single attempt
        } catch {
            XCTFail("unexpected: \(error)")
        }
        XCTAssertEqual(attempts, 1, "customCatalog.add must not retry on 5xx")
        await audd.close()
    }

    /// A pre-upload transport failure must also surface as a single attempt:
    /// the caller checks the error before sending the upload again.
    func testCustomCatalogAddConnectErrorDoesNotRetry() async throws {
        let session = mockSession()
        let attemptsLock = NSLock()
        var attempts = 0
        MockURLProtocol.register { request in
            attemptsLock.lock()
            attempts += 1
            attemptsLock.unlock()
            // URLError.cannotConnectToHost — would be retry-eligible under
            // .recognition / .mutating, must NOT be retried under .critical.
            throw URLError(.cannotConnectToHost)
        }
        let audd = try AudD(apiToken: "test", maxRetries: 3, backoffFactor: 0.001, urlSession: session)
        do {
            try await audd.customCatalog.add(audioID: 1, source: .data("audio".data(using: .utf8)!))
            XCTFail("expected error")
        } catch AudDError.connection {
            // expected — pre-upload connect failure surfaces after a single attempt
        } catch {
            XCTFail("unexpected: \(error)")
        }
        XCTAssertEqual(attempts, 1, "customCatalog.add must not retry on transport failure")
        await audd.close()
    }
}
