// Streams namespace + LongpollConsumer + helper coverage.
import XCTest
@testable import AudD

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class StreamsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    func testListStreamsEmpty() async throws {
        let session = mockSession()
        let payload = try fixtureData("getStreams_empty.json")
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        let streams = try await audd.streams.list()
        XCTAssertEqual(streams.count, 0)
        await audd.close()
    }

    func testListStreamsWithEntry() async throws {
        let session = mockSession()
        let body: [String: Any] = [
            "status": "success",
            "result": [
                ["radio_id": 7, "url": "https://example.com/stream", "stream_running": true, "longpoll_category": "abc123def"],
            ],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        let streams = try await audd.streams.list()
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(streams[0].radioID, 7)
        XCTAssertEqual(streams[0].streamRunning, true)
        XCTAssertEqual(streams[0].longpollCategory, "abc123def")
        await audd.close()
    }

    func testGetCallbackURLSurfacesCode19AsBlocked() async throws {
        // Direct getCallbackUrl call should surface as .blocked (code 19) per the
        // generic error mapping. The longpoll preflight wraps this differently.
        let session = mockSession()
        let payload = try fixtureData("error_19_no_callback_url.json")
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        do {
            _ = try await audd.streams.getCallbackURL()
            XCTFail("expected error")
        } catch let AudDError.api(detail) {
            XCTAssertEqual(detail.errorCode, 19)
            XCTAssertEqual(detail.kind, .blocked)
        } catch {
            XCTFail("unexpected: \(error)")
        }
        await audd.close()
    }

    func testDeriveLongpollCategoryFormula() {
        // Formula: md5(md5(token) + str(radio_id))[..9].
        // Verify by computing manually.
        let token = "test"
        let radioID = 1
        // md5("test") = 098f6bcd4621d373cade4e832627b4f6
        // md5("098f6bcd4621d373cade4e832627b4f61") = ...
        // We don't hardcode the expected output; just that it's 9 chars hex and
        // re-runs deterministic.
        let cat1 = Audd_deriveLongpollCategory(apiToken: token, radioID: radioID)
        let cat2 = Audd_deriveLongpollCategory(apiToken: token, radioID: radioID)
        XCTAssertEqual(cat1.count, 9)
        XCTAssertEqual(cat1, cat2)
        // Different radioID → different category
        let cat3 = Audd_deriveLongpollCategory(apiToken: token, radioID: 2)
        XCTAssertNotEqual(cat1, cat3)
        // All hex chars
        XCTAssertTrue(cat1.allSatisfy { $0.isHexDigit })
    }

    func testMD5KnownVectors() {
        // Standard MD5 test vectors from RFC 1321.
        XCTAssertEqual(Audd_md5Hex(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(Audd_md5Hex("abc"), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(Audd_md5Hex("The quick brown fox jumps over the lazy dog"),
                       "9e107d9d372bb6826bd81d3542a419d6")
    }

    func testAddReturnToURLAppendsCSVMetadata() throws {
        let url = "https://example.com/cb"
        let merged = try addReturnToURL(url, returnMetadata: ["apple_music", "spotify"])
        XCTAssertTrue(merged.contains("return=apple_music%2Cspotify") || merged.contains("return=apple_music,spotify"))
    }

    func testAddReturnToURLConflictRaises() {
        let url = "https://example.com/cb?return=spotify"
        do {
            _ = try addReturnToURL(url, returnMetadata: ["apple_music"])
            XCTFail("expected error")
        } catch let AudDError.api(detail) {
            XCTAssertTrue(detail.message.contains("return"))
        } catch {
            XCTFail("unexpected: \(error)")
        }
    }

    func testAddReturnToURLNoMetadataIsPassThrough() throws {
        let url = "https://example.com/cb"
        XCTAssertEqual(try addReturnToURL(url, returnMetadata: nil), url)
        XCTAssertEqual(try addReturnToURL(url, returnMetadata: []), url)
    }

    func testParseCallback() throws {
        let data = try fixtureData("streams_callback_with_result.json")
        let parsed = try Audd_parseCallback(data)
        guard case .match(let match) = parsed else {
            XCTFail("expected .match"); return
        }
        XCTAssertEqual(match.song?.artist, "Alan Walker, A$AP Rocky")
    }

    func testParseCallbackAlternativesSplit() throws {
        // Synthetic envelope with two results — top is `song`, second is in
        // `alternatives` and may carry a different artist/title (variant
        // catalog releases).
        let body: [String: Any] = [
            "result": [
                "radio_id": 7,
                "timestamp": "2020-04-13 10:31:43",
                "results": [
                    ["artist": "A", "title": "T1", "score": 100],
                    ["artist": "B", "title": "T2", "score": 95],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        let parsed = try Audd_parseCallback(data)
        guard case .match(let match) = parsed else {
            XCTFail("expected .match"); return
        }
        XCTAssertEqual(match.song?.artist, "A")
        XCTAssertEqual(match.alternatives.count, 1)
        XCTAssertEqual(match.alternatives[0].artist, "B")
        XCTAssertEqual(match.alternatives[0].title, "T2")
    }

    func testParseCallbackEmptyResultsYieldsMatchWithNilSong() throws {
        // An empty `results` array must NOT throw: a successful callback parses
        // into a match with `song == nil` and no alternatives.
        let body: [String: Any] = ["result": ["radio_id": 1, "results": []]]
        let data = try JSONSerialization.data(withJSONObject: body)
        let parsed = try Audd_parseCallback(data)
        guard case .match(let match) = parsed else {
            XCTFail("expected .match, got \(parsed)"); return
        }
        XCTAssertNil(match.song)
        XCTAssertTrue(match.alternatives.isEmpty)
        XCTAssertEqual(match.radioID, 1)
    }

    func testParseCallbackSongFromYourCatalogHasItsAudioID() throws {
        let body = Data(#"{"result":{"radio_id":1,"results":[{"audio_id":42,"score":100}]}}"#.utf8)
        guard case .match(let match) = try Audd_parseCallback(body) else {
            XCTFail("expected .match"); return
        }
        XCTAssertEqual(match.song?.audioID, 42)
        XCTAssertNil(match.song?.extras["audio_id"])
    }

    /// A field of the wrong type is `nil` and costs nothing else.
    func testParseCallbackWithFieldsOfTheWrongType() throws {
        let odd = Data(#"{"result":{"radio_id":[7],"timestamp":{"a":1},"play_length":[1],"results":[1,null,"x",{"title":7,"score":"85"}]}}"#.utf8)
        guard case .match(let match) = try Audd_parseCallback(odd) else {
            XCTFail("expected .match"); return
        }
        XCTAssertNil(match.radioID)
        XCTAssertNil(match.timestamp)
        XCTAssertNil(match.playLength)
        XCTAssertEqual(match.song?.title, "7")
        XCTAssertEqual(match.song?.score, 85)
        XCTAssertTrue(match.alternatives.isEmpty)

        for body in [#"{"result":{"results":"x"}}"#, #"{"result":{"results":null}}"#, #"{"result":{}}"#] {
            guard case .match(let noSong) = try Audd_parseCallback(Data(body.utf8)) else {
                XCTFail("expected .match: \(body)"); return
            }
            XCTAssertNil(noSong.song, body)
        }

        let problem = Data(#"{"notification":{"radio_id":[3],"stream_running":[1],"notification_code":{"a":1},"notification_message":"can't connect"},"time":{"a":1}}"#.utf8)
        guard case .notification(let notification) = try Audd_parseCallback(problem) else {
            XCTFail("expected .notification"); return
        }
        XCTAssertNil(notification.radioID)
        XCTAssertNil(notification.streamRunning)
        XCTAssertNil(notification.notificationCode)
        XCTAssertEqual(notification.notificationMessage, "can't connect")
        XCTAssertNil(notification.time)
    }

    /// Anyone can POST to a callback URL. A number that doesn't fit in an `Int`
    /// is `nil`; it must not stop the program.
    func testParseCallbackWithNumbersThatDoNotFit() throws {
        for number in ["1e19", "-1e19", "99999999999999999999", "-99999999999999999999", "9223372036854775808", #""1e19""#] {
            let song = Data("{\"result\":{\"radio_id\":\(number),\"play_length\":\(number),\"results\":[{\"title\":\"T\",\"score\":\(number),\"audio_id\":\(number)}]}}".utf8)
            guard case .match(let match) = try Audd_parseCallback(song) else {
                XCTFail("expected .match for \(number)"); return
            }
            XCTAssertNil(match.radioID, number)
            XCTAssertNil(match.playLength, number)
            XCTAssertNil(match.song?.score, number)
            XCTAssertNil(match.song?.audioID, number)
            XCTAssertEqual(match.song?.title, "T", number)

            let problem = Data("{\"notification\":{\"radio_id\":\(number),\"notification_code\":\(number),\"notification_message\":\"m\"},\"time\":\(number)}".utf8)
            guard case .notification(let notification) = try Audd_parseCallback(problem) else {
                XCTFail("expected .notification for \(number)"); return
            }
            XCTAssertNil(notification.radioID, number)
            XCTAssertNil(notification.notificationCode, number)
            XCTAssertNil(notification.time, number)
            XCTAssertEqual(notification.notificationMessage, "m", number)
        }
    }

    func testParseCallbackNotificationOfTheWrongTypeNeverHidesAResult() throws {
        for value in ["null", "[]", #""x""#] {
            let body = Data("{\"notification\":\(value),\"result\":{\"results\":[{\"title\":\"T\"}]}}".utf8)
            guard case .match(let match) = try Audd_parseCallback(body) else {
                XCTFail("expected .match for \(value)"); return
            }
            XCTAssertEqual(match.song?.title, "T")
        }
    }

    func testParseCallbackTimeAsText() throws {
        let body = Data(#"{"notification":{"notification_code":650},"time":"1766358000"}"#.utf8)
        guard case .notification(let notification) = try Audd_parseCallback(body) else {
            XCTFail("expected .notification"); return
        }
        XCTAssertEqual(notification.time, 1766358000)
    }

    func testParseCallbackOfSomethingElseIsASerializationError() {
        let bodies = [
            "", "hello", "null", "7", #""x""#, "[]", "{}",
            #"{"notification":null}"#, #"{"notification":[]}"#, #"{"notification":"x"}"#,
            #"{"result":null}"#, #"{"result":[]}"#,
        ]
        for body in bodies {
            XCTAssertThrowsError(try Audd_parseCallback(Data(body.utf8)), body) { error in
                guard case AudDError.serializationError = error else {
                    return XCTFail("\(body): \(error)")
                }
            }
        }
    }

    /// Nothing in a body may end the program, whatever stack the thread has.
    func testParseCallbackWithNestedListsAndASmallStack() {
        let places = [
            #"{"result":{"radio_id":1,"results":[{"artist":"A","title":"T","x":@}]}}"#,
            #"{"result":{"radio_id":1,"results":[{"artist":"A","title":"T"}],"x":@}}"#,
            #"{"notification":{"radio_id":1,"notification_code":650,"x":@}}"#,
            #"{"x":@}"#,
        ]
        let done = expectation(description: "every body is read or refused")
        let thread = Thread {
            for place in places {
                for (open, close) in [("[", "]"), (#"{"a":"#, "}")] {
                    for levels in [20, 200, 500, 600, 5_000, 100_000] {
                        let nested = String(repeating: open, count: levels) + "1" + String(repeating: close, count: levels)
                        let body = Data(place.replacingOccurrences(of: "@", with: nested).utf8)
                        let event = try? Streams.parseCallback(body)
                        if levels == 20 && place != places[3] { XCTAssertNotNil(event, place) }
                    }
                }
            }
            // In UTF-16, the bytes of other characters look like quotation marks and brackets.
            let nested = String(repeating: "[", count: 5_000) + String(repeating: "]", count: 5_000)
            for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf16, .utf32] {
                let body = #"{"result":{"radio_id":1,"results":[{"title":"\u{2200}","x":\#(nested)}]}}"#.data(using: encoding)!
                XCTAssertNil(try? Streams.parseCallback(body), "\(encoding)")
            }
            done.fulfill()
        }
        #if os(Linux)
        thread.stackSize = 128 * 1024 // what threads have in a program linked with musl
        #else
        thread.stackSize = 512 * 1024 // what a second thread has on Apple platforms
        #endif
        thread.start()
        wait(for: [done], timeout: 60)
    }

    func testParseCallbackNestedTooDeeplyIsASerializationError() throws {
        func body(_ levels: Int) -> String {
            // Two levels come from the body and its notification block.
            let lists = String(repeating: "[", count: levels - 2) + String(repeating: "]", count: levels - 2)
            return #"{"notification":{"notification_code":650,"x":\#(lists)}}"#
        }
        guard case .notification(let notification) = try Streams.parseCallback(Data(body(32).utf8)) else {
            XCTFail("expected .notification"); return
        }
        XCTAssertEqual(notification.notificationCode, 650)
        XCTAssertThrowsError(try Streams.parseCallback(Data(body(33).utf8))) { error in
            guard case AudDError.serializationError(let message, let rawText) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(message, "callback body has more than 32 nested levels")
            XCTAssertEqual(rawText, body(33))
        }
    }

    func testParseCallbackBracketsInTextsAreNotLevels() throws {
        let brackets = String(repeating: "[{", count: 200)
        for title in [brackets, "\"" + brackets, "\\", "\\\"" + brackets, "\u{2200}" + brackets] {
            let song: [String: Any] = ["title": title, "artist": brackets]
            let body = try JSONSerialization.data(withJSONObject: ["result": ["radio_id": 7, "results": [song]]])
            guard case .match(let match) = try Streams.parseCallback(body) else {
                XCTFail("expected .match for \(title)"); return
            }
            XCTAssertEqual(match.song?.title, title)
            XCTAssertEqual(match.song?.artist, brackets)
        }
    }

    func testParseCallbackNeitherKeyThrows() throws {
        let body: [String: Any] = ["status": "weird"]
        let data = try JSONSerialization.data(withJSONObject: body)
        XCTAssertThrowsError(try Audd_parseCallback(data))
    }

    // MARK: - longpoll(radioID:) overload

    func testLongpollByRadioIDDerivesSameCategory() async throws {
        // Calling longpoll(radioID:) must hit the longpoll endpoint with the
        // category that `deriveLongpollCategory(radioID:)` produces locally.
        let session = mockSession()
        let payload = try fixtureData("longpoll_no_events.json")
        nonisolated(unsafe) var capturedCategory: String?
        MockURLProtocol.register { request in
            // Route based on URL path: skip callback preflight (won't run with
            // skipCallbackCheck), capture category from the longpoll GET.
            if request.url?.path.contains("longpoll") == true {
                let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
                capturedCategory = comps?.queryItems?.first(where: { $0.name == "category" })?.value
                return (makeJSONResponse(request.url!, body: payload), payload)
            }
            throw MockHandlerSkip.skip
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        let expected = audd.streams.deriveLongpollCategory(radioID: 1)

        let poll = try await audd.streams.longpoll(
            radioID: 1,
            options: LongpollOptions(timeout: 1, skipCallbackCheck: true)
        )
        // Give the loop one tick to fetch.
        try await Task.sleep(nanoseconds: 100_000_000)
        await poll.close()

        XCTAssertEqual(capturedCategory, expected)
        XCTAssertEqual(expected.count, 9)
        await audd.close()
    }

    func testLongpollRequestNeverCarriesTheToken() async throws {
        let token = "longpoll-secret-token-123"
        let session = mockSession()
        let payload = try fixtureData("longpoll_no_events.json")
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: token, urlSession: session)
        let poll = try await audd.streams.longpoll(
            radioID: 1,
            options: LongpollOptions(timeout: 90, skipCallbackCheck: true)
        )
        let sawTwo = await waitUntil { MockURLProtocol.requestLog.count >= 2 }
        XCTAssertTrue(sawTwo)
        await poll.close()

        for request in MockURLProtocol.requestLog {
            XCTAssertTrue(request.url?.path.contains("longpoll") ?? false)
            XCTAssertFalse(request.url?.absoluteString.contains(token) ?? true)
            XCTAssertFalse(request.url?.absoluteString.contains("api_token") ?? true)
            for (name, value) in request.allHTTPHeaderFields ?? [:] {
                XCTAssertFalse(value.contains(token), "header \(name) carries the token")
            }
            XCTAssertNil(MockURLProtocol.bodyData(for: request).flatMap { $0.isEmpty ? nil : $0 })
            // The server may hold the request for 90 s; the client waits longer.
            XCTAssertEqual(request.timeoutInterval, 105, accuracy: 0.001)
        }
        let second = URLComponents(url: MockURLProtocol.requestLog[1].url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(second?.queryItems?.first { $0.name == "since_time" }?.value, "1777901270049")
        await audd.close()
    }

    func testCachedStreamsUsesTheRotatedToken() async throws {
        let audd = try AudD(apiToken: "old-token")
        let streams = audd.streams
        try await audd.setApiToken("new-token")
        XCTAssertEqual(
            streams.deriveLongpollCategory(radioID: 5),
            Audd_deriveLongpollCategory(apiToken: "new-token", radioID: 5)
        )
        await audd.close()
    }

    func testParseCallbackNeedsNoAwait() throws {
        // A synchronous webhook handler can reach the parser directly.
        func handle(_ audd: AudD, _ body: Data) throws -> CallbackEvent {
            return try audd.streams.parseCallback(body)
        }
        let audd = try AudD(apiToken: "test")
        let event = try handle(audd, try fixtureData("streams_callback_with_result.json"))
        guard case .match(let match) = event else {
            return XCTFail("expected .match, got \(event)")
        }
        XCTAssertEqual(match.radioID, 7)
    }

    /// A server that only receives callbacks needs no client, and so no token.
    func testParseCallbackNeedsNoClient() throws {
        let event = try Streams.parseCallback(try fixtureData("streams_callback_with_result.json"))
        guard case .match(let match) = event else {
            return XCTFail("expected .match, got \(event)")
        }
        XCTAssertEqual(match.radioID, 7)
        XCTAssertThrowsError(try Streams.parseCallback(Data("hello".utf8))) { error in
            guard case AudDError.serializationError = error else {
                return XCTFail("\(error)")
            }
        }
    }

    func testSetCallbackURLKeepsPlusAndAmpersandInTheURL() async throws {
        let session = mockSession()
        let payload = Data("{\"status\":\"success\",\"result\":null}".utf8)
        MockURLProtocol.register { request in
            (makeJSONResponse(request.url!, body: payload), payload)
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        let callback = "https://example.com/cb?sig=a+b/c=&x=1 2"
        try await audd.streams.setCallbackURL(callback)

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        let body = String(decoding: try XCTUnwrap(MockURLProtocol.bodyData(for: request)), as: UTF8.self)
        XCTAssertFalse(body.contains("+"), "a literal + would be read as a space")
        // Decode the way a form parser does.
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            let decode = { (s: String) in s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s }
            fields[decode(parts[0])] = parts.count > 1 ? decode(parts[1]) : ""
        }
        XCTAssertEqual(fields["url"], callback)
        XCTAssertEqual(fields["api_token"], "test")
        await audd.close()
    }

    func testFormEncodingEscapesEverythingButUnreserved() {
        XCTAssertEqual(formURLEncode("aZ09-._~"), "aZ09-._~")
        XCTAssertEqual(formURLEncode("a+b&c=d e/é"), "a%2Bb%26c%3Dd%20e%2F%C3%A9")
    }

    func testLongpollByCategoryStillWorks() async throws {
        // Tokenless / pre-derived form remains the path for share-without-token.
        let session = mockSession()
        let payload = try fixtureData("longpoll_no_events.json")
        nonisolated(unsafe) var capturedCategory: String?
        MockURLProtocol.register { request in
            if request.url?.path.contains("longpoll") == true {
                let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
                capturedCategory = comps?.queryItems?.first(where: { $0.name == "category" })?.value
                return (makeJSONResponse(request.url!, body: payload), payload)
            }
            throw MockHandlerSkip.skip
        }
        let audd = try AudD(apiToken: "test", urlSession: session)
        let poll = try await audd.streams.longpoll(
            category: "abc123def",
            options: LongpollOptions(timeout: 1, skipCallbackCheck: true)
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        await poll.close()

        XCTAssertEqual(capturedCategory, "abc123def")
        await audd.close()
    }
}
