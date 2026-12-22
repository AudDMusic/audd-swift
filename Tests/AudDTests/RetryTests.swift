// Retry policy unit tests.
import XCTest
@testable import AudD

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class RetryTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    func testStatusRetryEligibility() {
        // READ retries 408, 429, 500
        XCTAssertTrue(shouldRetryStatus(408, retryClass: .read))
        XCTAssertTrue(shouldRetryStatus(429, retryClass: .read))
        XCTAssertTrue(shouldRetryStatus(503, retryClass: .read))
        XCTAssertFalse(shouldRetryStatus(404, retryClass: .read))
        // RECOGNITION retries only 5xx
        XCTAssertTrue(shouldRetryStatus(503, retryClass: .recognition))
        XCTAssertFalse(shouldRetryStatus(429, retryClass: .recognition))
        XCTAssertFalse(shouldRetryStatus(408, retryClass: .recognition))
        // MUTATING retries nothing on status (side effects may have happened)
        XCTAssertFalse(shouldRetryStatus(503, retryClass: .mutating))
        XCTAssertFalse(shouldRetryStatus(429, retryClass: .mutating))
        // CRITICAL retries nothing on status (customCatalog.add is sent once)
        XCTAssertFalse(shouldRetryStatus(503, retryClass: .critical))
        XCTAssertFalse(shouldRetryStatus(500, retryClass: .critical))
    }

    func testCriticalPolicyClampsToOneAttempt() {
        // Even when a caller passes maxAttempts > 1, .critical hard-clamps
        // to a single attempt: customCatalog.add is never re-sent
        // automatically.
        let p = RetryPolicy(retryClass: .critical, maxAttempts: 5)
        XCTAssertEqual(p.maxAttempts, 1)
    }

    func testCriticalPolicyDoesNotRetryConnectErrors() {
        // Connect-class URLErrors are retry-eligible under .recognition and
        // .mutating, but .critical never retries them: the caller checks the
        // error and decides whether to send the upload again.
        let err = URLError(.cannotConnectToHost)
        XCTAssertFalse(shouldRetryError(err, retryClass: .critical))
        // Sanity-check: same error IS retryable for .mutating.
        XCTAssertTrue(shouldRetryError(err, retryClass: .mutating))
    }

    func testRecognitionRetriesOn5xxThenSucceeds() async throws {
        let session = mockSession()
        let goodBody = try fixtureData("recognize_basic.json")
        var attempts = 0
        let attemptsLock = NSLock()
        MockURLProtocol.register { request in
            attemptsLock.lock()
            attempts += 1
            let attempt = attempts
            attemptsLock.unlock()
            if attempt == 1 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, "Service Unavailable".data(using: .utf8)!)
            }
            return (makeJSONResponse(request.url!, body: goodBody), goodBody)
        }
        let audd = try AudD(apiToken: "test", maxRetries: 3, backoffFactor: 0.001, urlSession: session)
        let result = try await audd.recognize("https://audd.tech/example.mp3")
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(result?.artist, "Tears For Fears")
        await audd.close()
    }

    func testRecognitionIsSentOnceWhenTheServerMayHaveReceivedIt() async throws {
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            let attempts = try await attemptsWhenEveryRequestFails(with: code) { audd in
                _ = try await audd.recognize(.data(Data("audio".utf8)))
            }
            XCTAssertEqual(attempts, 1, "\(code)")
        }
    }

    func testEnterpriseRecognitionIsSentOnceAfterATimeout() async throws {
        let attempts = try await attemptsWhenEveryRequestFails(with: .timedOut) { audd in
            _ = try await audd.recognizeEnterprise(.data(Data("audio".utf8)), limit: 1)
        }
        XCTAssertEqual(attempts, 1)
    }

    func testStreamChangeIsSentOnceWhenTheServerMayHaveReceivedIt() async throws {
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            let attempts = try await attemptsWhenEveryRequestFails(with: code) { audd in
                try await audd.streams.delete(radioID: 1)
            }
            XCTAssertEqual(attempts, 1, "\(code)")
        }
    }

    func testReadIsSentAgainAfterATimeout() async throws {
        let attempts = try await attemptsWhenEveryRequestFails(with: .timedOut) { audd in
            _ = try await audd.streams.list()
        }
        XCTAssertEqual(attempts, 3)
    }

    func testRecognitionIsSentAgainWhenNoConnectionCouldBeMade() async throws {
        for code in [URLError.Code.cannotFindHost, .cannotConnectToHost, .secureConnectionFailed] {
            let attempts = try await attemptsWhenEveryRequestFails(with: code) { audd in
                _ = try await audd.recognize(.data(Data("audio".utf8)))
            }
            XCTAssertEqual(attempts, 3, "\(code)")
        }
    }

    func testANegativeBackoffFactorMeansNoPause() async throws {
        let attempts = try await attemptsWhenEveryRequestFails(with: .cannotFindHost, backoffFactor: -1) { audd in
            _ = try await audd.recognize("https://audd.tech/example.mp3")
        }
        XCTAssertEqual(attempts, 3)
    }

    /// Lets every request fail with `code`, and returns how many the call sent.
    private func attemptsWhenEveryRequestFails(
        with code: URLError.Code,
        backoffFactor: Double = 0.001,
        call: (AudD) async throws -> Void
    ) async throws -> Int {
        MockURLProtocol.reset()
        MockURLProtocol.register { _ in throw URLError(code) }
        let session = mockSession()
        let audd = try AudD(
            apiToken: "test", maxRetries: 3, backoffFactor: backoffFactor,
            urlSession: session, enterpriseURLSession: session
        )
        do {
            try await call(audd)
            XCTFail("expected an error")
        } catch AudDError.connection {
            // expected
        }
        await audd.close()
        return MockURLProtocol.requestLog.count
    }
}
