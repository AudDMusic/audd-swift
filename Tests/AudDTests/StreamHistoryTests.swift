// Stored plays and airplay reports: `streams.plays`, `playsPage`, `report` and
// `reportFile`. A `HistoryServer` gives each request its answer.
import XCTest
@testable import AudD

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let day: TimeInterval = 86_400
private let start = Date(timeIntervalSince1970: 1_797_724_800) // 2026-12-20 00:00 UTC
private let end = start + day

private let playFirst = #"""
    {"play_id": "pl_47960ecf3bd0259a", "start_time": 1797762703, "radio_id": 7,
     "timestamp": "2026-12-20 10:31:43", "play_length": 111, "results": [
      {"score": 100, "artist": "Alan Walker, A$AP Rocky", "title": "Live Fast (PUBGM)", "album": "Live Fast (PUBGM)",
       "release_date": "2019-07-25", "label": "MER Recordings", "timecode": "00:42", "song_link": "https://lis.tn/LiveFastPUBGM"},
      {"score": 80, "artist": "Somebody Else", "title": "Live Fast (Cover)", "timecode": "00:42"}]}
    """#
private let playSecond = #"""
    {"play_id": "pl_1c05a7e2f4b8d913", "start_time": 1797762962, "radio_id": 8,
     "timestamp": "2026-12-20 10:36:02", "play_length": null, "results": [
      {"score": 87, "artist": "Alan Walker, A$AP Rocky", "title": "Live Fast (PUBGM)", "album": "Live Fast (PUBGM)",
       "release_date": "2019-07-25", "label": "MER Recordings", "timecode": "00:09", "song_link": "https://lis.tn/LiveFastPUBGM",
       "isrc": "NOG841903010", "upc": "886447859193"}]}
    """#
private let playThird = #"""
    {"play_id": "pl_5e21bb07c96f3a48", "start_time": 1797763215, "radio_id": 7,
     "timestamp": "2026-12-20 10:40:15", "play_length": 187, "results": [{"score": 100, "timecode": "00:31", "audio_id": 146}]}
    """#
private let first = "pl_47960ecf3bd0259a", second = "pl_1c05a7e2f4b8d913", third = "pl_5e21bb07c96f3a48"

private let reportRows = #"""
    {"rows": [
     {"radio_id": 7, "date": "2026-12-20", "artist": "Alan Walker, A$AP Rocky", "title": "Live Fast (PUBGM)",
      "album": "Live Fast (PUBGM)", "label": "MER Recordings", "isrc": "", "upc": "", "plays": 14, "play_length": 1554},
     {"radio_id": 7, "date": "2026-12-20", "artist": "", "title": "", "album": "", "label": "", "isrc": "", "upc": "",
      "audio_id": 146, "plays": 2, "play_length": 374},
     {"radio_id": 8, "date": "2026-12-20", "artist": "Alan Walker, A$AP Rocky", "title": "Live Fast (PUBGM)",
      "album": "Live Fast (PUBGM)", "label": "MER Recordings", "isrc": "NOG841903010", "upc": "886447859193",
      "plays": 3, "play_length": 0}]}
    """#
private let csv = Data([0xEF, 0xBB, 0xBF])
    + Data("radio_id,date,artist,title\r\n7,2026-12-20,Bj\u{F6}rk,\"Army of Me, live\"\r\n".utf8)
private let xlsx = Data([0x50, 0x4B, 0x03, 0x04, 0xFF, 0x00, 0x0D, 0x0A])
private let xlsxType = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

private struct Answer {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    /// The request fails with this instead.
    var failure: URLError.Code?

    static func json(_ body: String, status: Int = 200) -> Answer {
        return Answer(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: Data(body.utf8))
    }

    static func success(_ result: String) -> Answer {
        return .json(#"{"status": "success", "result": \#(result)}"#)
    }

    /// A page with these plays. `cursor` is a JSON value.
    static func page(_ plays: String..., cursor: String = "null") -> Answer {
        return .success(#"{"plays": [\#(plays.joined(separator: ","))], "next_cursor": \#(cursor)}"#)
    }

    static func error(_ code: Int, _ message: String = "Internal error.") -> Answer {
        return .json(#"{"status": "error", "error": {"error_code": \#(code), "error_message": "\#(message)"}}"#)
    }

    static func file(_ body: Data, type: String? = "text/csv; charset=utf-8", disposition: String? = nil, status: Int = 200) -> Answer {
        let headers = ["content-type": type, "content-disposition": disposition].compactMapValues { $0 }
        return Answer(status: status, headers: headers, body: body)
    }

    static let webPage = file(Data("<html>Sign in to this network</html>".utf8), type: "Text/HTML; charset=utf-8")
}

/// Gives its answers one after another, and keeps what was asked. A request
/// too many gets the error 1000.
private final class HistoryServer: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Answer]
    private var asked: [(request: URLRequest, fields: [String: String])] = []

    init(_ answers: [Answer]) {
        self.answers = answers
        MockURLProtocol.reset()
        MockURLProtocol.register { try self.answer($0) }
    }

    private func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data?) {
        var form = URLComponents()
        form.percentEncodedQuery = MockURLProtocol.bodyData(for: request).map { String(decoding: $0, as: UTF8.self) }
        var fields: [String: String] = [:]
        for item in form.queryItems ?? [] { fields[item.name] = item.value }

        lock.lock(); defer { lock.unlock() }
        asked.append((request, fields))
        let answer = answers.isEmpty ? .error(1000, "a request too many") : answers.removeFirst()
        if let failure = answer.failure { throw URLError(failure) }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers
        )!
        return (response, answer.body)
    }

    private var all: [(request: URLRequest, fields: [String: String])] {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    /// The fields of each request, without the api_token.
    var fields: [[String: String]] { all.map { $0.fields.filter { $0.key != "api_token" } } }
    var tokens: [String?] { all.map { $0.fields["api_token"] } }
    var requests: [String] { all.map { "\($0.request.httpMethod ?? "") \($0.request.url?.absoluteString ?? "")" } }
    var timeouts: [TimeInterval] { all.map(\.request.timeoutInterval) }
}

private final class Clock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private func cancelCurrentTask() {
    withUnsafeCurrentTask { $0?.cancel() }
}

final class StreamHistoryTests: XCTestCase {
    private func makeStreams(maxRetries: Int = 3, _ answers: Answer...) throws -> (Streams, HistoryServer) {
        let audd = try AudD(apiToken: "test-token", maxRetries: maxRetries, backoffFactor: 0.001, urlSession: mockSession())
        return (audd.streams, HistoryServer(answers))
    }

    private func ids(_ plays: StreamPlays) async throws -> [String] {
        return try await plays.reduce(into: []) { $0.append($1.playID ?? "") }
    }

    private struct Call {
        let name: String
        let run: (Streams) async throws -> Void
    }

    /// The four methods with the same parameters. `plays` is read to its end.
    private func calls(
        radioIDs: [Int]? = nil, from: Date = start, to: Date = end, extraParameters: [String: String]? = nil
    ) -> [Call] {
        return [
            Call(name: "plays") {
                _ = try await self.ids($0.plays(radioIDs: radioIDs, from: from, to: to, extraParameters: extraParameters))
            },
            Call(name: "playsPage") {
                _ = try await $0.playsPage(radioIDs: radioIDs, from: from, to: to, extraParameters: extraParameters)
            },
            Call(name: "report") {
                _ = try await $0.report(from: from, to: to, radioIDs: radioIDs, extraParameters: extraParameters)
            },
            Call(name: "reportFile") {
                _ = try await $0.reportFile(from: from, to: to, format: "csv", radioIDs: radioIDs, extraParameters: extraParameters)
            },
        ]
    }

    /// What `call` answers when it works.
    private func good(_ call: Call) -> Answer {
        switch call.name {
        case "report": return .success(reportRows)
        case "reportFile": return .file(csv)
        default: return .page(playFirst)
        }
    }

    /// The error `work` ends with.
    private func failure(_ work: () async throws -> Void) async -> AudDError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? AudDError
        }
    }

    // MARK: - One page of plays

    func testAPageHasTypedPlays() async throws {
        let (streams, server) = try makeStreams(.page(playFirst, playSecond, playThird, cursor: #""next""#))
        let page = try await streams.playsPage(radioIDs: [7, 8], from: start, to: end, order: "desc", limit: 3, cursor: "abc")
        XCTAssertEqual(server.requests, ["POST https://api.audd.io/getStreamPlays/"])
        XCTAssertEqual(server.tokens, ["test-token"])
        XCTAssertEqual(server.fields, [[
            "radio_id": "7,8", "from_time": "1797724800", "to_time": "1797811200", "order": "desc", "limit": "3", "cursor": "abc",
        ]])

        XCTAssertEqual(page.nextCursor, "next")
        XCTAssertEqual(page.extras, [:])
        XCTAssertEqual(page.plays.map(\.playID), [first, second, third])
        XCTAssertEqual(page.plays.map(\.startTime), [1_797_762_703, 1_797_762_962, 1_797_763_215])
        XCTAssertEqual(page.plays.map(\.radioID), [7, 8, 7])
        XCTAssertEqual(page.plays.map(\.timestamp), ["2026-12-20 10:31:43", "2026-12-20 10:36:02", "2026-12-20 10:40:15"])
        XCTAssertEqual(page.plays.map(\.playLength), [111, nil, 187])
        XCTAssertEqual(page.plays.map(\.song.artist), ["Alan Walker, A$AP Rocky", "Alan Walker, A$AP Rocky", nil])
        XCTAssertEqual(page.plays.map(\.song.isrc), [nil, "NOG841903010", nil])
        XCTAssertEqual(page.plays.map(\.song.audioID), [nil, nil, 146])
        XCTAssertEqual(page.plays.map { $0.alternatives.map(\.title) }, [["Live Fast (Cover)"], [], []])
    }

    func testCodeForAMatchWorksWithAPlay() async throws {
        let (streams, _) = try makeStreams(.page(playFirst), .page(playFirst))
        let play = try await streams.playsPage().plays[0]

        var callback = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(playFirst.utf8)) as? [String: Any])
        callback["play_id"] = nil
        callback["start_time"] = nil
        guard case .match(let match) = try Streams.parseCallback(jsonData(["status": "success", "result": callback])) else {
            return XCTFail("not a match")
        }
        XCTAssertEqual(play.match.radioID, match.radioID)
        XCTAssertEqual(play.match.timestamp, match.timestamp)
        XCTAssertEqual(play.match.playLength, match.playLength)
        XCTAssertNotNil(match.song)
        XCTAssertEqual(play.match.song, match.song)
        XCTAssertEqual(play.match.alternatives, match.alternatives)
        XCTAssertEqual(play.match.extras, [:])

        // The play as the API sent it, with everything in it.
        let raw = try JSONDecoder().decode(AnyCodable.self, from: Data(playFirst.utf8))
        XCTAssertEqual(play.rawResponse, raw)
        XCTAssertEqual(play.match.rawResponse, raw)
        let again = try await streams.playsPage().plays[0]
        XCTAssertEqual(play, again)
    }

    // MARK: - What is sent

    func testOnlyWhatWasGivenIsSent() async throws {
        let (streams, server) = try makeStreams(.page(), .page(), .page(), .success(#"{"rows": []}"#), .file(csv))
        _ = try await streams.playsPage()
        _ = try await streams.playsPage(cursor: "abc")
        _ = try await ids(streams.plays())
        _ = try await streams.report(from: start, to: end)
        _ = try await streams.reportFile(from: start, to: end, format: "csv")
        XCTAssertEqual(server.fields, [
            [:],
            ["cursor": "abc"],
            ["order": "asc", "limit": "100"],
            ["from_time": "1797724800", "to_time": "1797811200"],
            ["from_time": "1797724800", "to_time": "1797811200", "format": "csv"],
        ])
        XCTAssertEqual(server.requests, [
            "POST https://api.audd.io/getStreamPlays/", "POST https://api.audd.io/getStreamPlays/",
            "POST https://api.audd.io/getStreamPlays/", "POST https://api.audd.io/getStreamReport/",
            "POST https://api.audd.io/getStreamReport/",
        ])
        XCTAssertEqual(server.tokens, Array(repeating: "test-token", count: 5))
    }

    func testAllParametersOfAReport() async throws {
        let (streams, server) = try makeStreams(.success(reportRows), .file(xlsx, type: xlsxType))
        let sent = [
            "from_time": "1797724800", "to_time": "1797811200", "radio_id": "7,8",
            "group_by": "song,day", "timezone": "Europe/Berlin", "new": "1",
        ]
        _ = try await streams.report(
            from: start, to: end, radioIDs: [7, 8], groupBy: "song,day", timezone: "Europe/Berlin", extraParameters: ["new": "1"]
        )
        _ = try await streams.reportFile(
            from: start, to: end, format: "xlsx",
            radioIDs: [7, 8], groupBy: "song,day", timezone: "Europe/Berlin", extraParameters: ["new": "1"]
        )
        XCTAssertEqual(server.fields, [sent, sent.merging(["format": "xlsx"]) { $1 }])
    }

    func testTimesAreWholeSecondsRoundedDown() async throws {
        for call in calls(from: Date(timeIntervalSince1970: -1.5), to: Date(timeIntervalSince1970: 0.75)) {
            let (streams, server) = try makeStreams(good(call))
            try await call.run(streams)
            XCTAssertEqual(server.fields.map { $0["from_time"] }, ["-2"], call.name)
            XCTAssertEqual(server.fields.map { $0["to_time"] }, ["0"], call.name)
        }
    }

    func testTypedParametersWinOverExtraParameters() async throws {
        let extra = [
            "new": "1", "radio_id": "9", "from_time": "5", "to_time": "6", "order": "up", "limit": "5",
            "timezone": "Asia/Tokyo", "format": "pdf",
        ]
        for call in calls(radioIDs: [7], extraParameters: extra) {
            let (streams, server) = try makeStreams(good(call))
            try await call.run(streams)
            var sent = extra.merging(["radio_id": "7", "from_time": "1797724800", "to_time": "1797811200"]) { $1 }
            if call.name == "plays" { sent.merge(["order": "asc", "limit": "100"]) { $1 } }
            if call.name == "reportFile" { sent["format"] = "csv" }
            XCTAssertEqual(server.fields, [sent], call.name)
        }
    }

    /// The API refuses other values for what a cursor stands for.
    func testOnlyPlaysLeavesOutWhatTheCursorStandsFor() async throws {
        let extra = ["new": "1", "radio_id": "9", "from_time": "5", "to_time": "6", "order": "up", "limit": "5"]
        let (streams, server) = try makeStreams(.page(playFirst, cursor: #""one""#), .page(), .page())
        _ = try await ids(streams.plays(pageSize: 20, extraParameters: extra))
        _ = try await streams.playsPage(cursor: "abc", extraParameters: extra)
        XCTAssertEqual(server.fields, [
            ["new": "1", "radio_id": "9", "from_time": "5", "to_time": "6", "order": "asc", "limit": "20"],
            ["new": "1", "cursor": "one", "limit": "20"],
            ["new": "1", "radio_id": "9", "from_time": "5", "to_time": "6", "order": "up", "limit": "5", "cursor": "abc"],
        ])
    }

    // MARK: - What is refused before anything is sent

    func testAnEmptyListOfStreamsIsRefused() async throws {
        let (streams, server) = try makeStreams()
        for call in calls(radioIDs: []) {
            let error = await failure { try await call.run(streams) }
            guard case .invalidArgument(let message) = error else { return XCTFail("\(call.name): \(String(describing: error))") }
            XCTAssertTrue(message.contains("radioIDs is empty"), message)
        }
        XCTAssertThrowsError(try streams.plays(radioIDs: []), "already when plays is called")
        XCTAssertEqual(server.fields, [])
    }

    func testADateThatIsNoNumberOfSecondsIsRefused() async throws {
        let (streams, server) = try makeStreams()
        for seconds in [Double.nan, .infinity, -.infinity, 1e300] {
            let date = Date(timeIntervalSince1970: seconds)
            for (name, calls) in [("from", calls(from: date)), ("to", calls(to: date))] {
                for call in calls {
                    let error = await failure { try await call.run(streams) }
                    guard case .invalidArgument(let message) = error else {
                        return XCTFail("\(call.name), \(seconds): \(String(describing: error))")
                    }
                    XCTAssertTrue(message.contains("`\(name)`"), message)
                }
            }
            XCTAssertThrowsError(try streams.plays(from: date), "already when plays is called")
        }
        XCTAssertEqual(server.fields, [])
    }

    func testPlaysRefusesARangeOfMoreThan100Years() throws {
        var (streams, server) = try makeStreams()
        streams.now = { start }
        let years100 = 36_525 * day
        let ranges: [(Date, Date?)] = [
            (start, Date(timeIntervalSince1970: start.timeIntervalSince1970 * 1000)), // milliseconds read as seconds
            (start, .distantFuture),
            (start, start + years100 + 1),
            (.distantPast, nil),
            (start - years100 - 1, nil),
        ]
        // Only the calls. Reading the plays would be thousands of requests.
        for (from, to) in ranges {
            XCTAssertThrowsError(try streams.plays(from: from, to: to), "\(from)") { error in
                guard case AudDError.invalidArgument(let message) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(message.contains("more than 100 years"), message)
                XCTAssertTrue(message.contains("Leave `to` out"), message)
            }
        }
        XCTAssertNoThrow(try streams.plays(from: start, to: start + years100))
        XCTAssertNoThrow(try streams.plays(from: start - years100))
        XCTAssertEqual(server.fields, [])
    }

    // MARK: - All plays

    func testPagesAreRequestedWhenTheyAreNeeded() async throws {
        let (streams, server) = try makeStreams(
            .page(playFirst, playSecond, cursor: #""one""#), .page(cursor: #""two""#), .page(playThird)
        )
        var plays = try streams.plays(radioIDs: [7], from: start, to: end, pageSize: 2).makeAsyncIterator()
        XCTAssertEqual(server.fields.count, 0, "nothing is sent before the first play is read")
        var read = [try await plays.next()?.playID]
        read.append(try await plays.next()?.playID)
        XCTAssertEqual(read, [first, second])
        XCTAssertEqual(server.fields.count, 1, "the next page isn't needed yet")
        read = [try await plays.next()?.playID]
        read.append(try await plays.next()?.playID)
        read.append(try await plays.next()?.playID)
        XCTAssertEqual(read, [third, nil, nil], "an empty page with a cursor isn't the end")
        XCTAssertEqual(server.fields, [
            ["radio_id": "7", "from_time": "1797724800", "to_time": "1797811200", "order": "asc", "limit": "2"],
            ["cursor": "one", "limit": "2"],
            ["cursor": "two", "limit": "2"],
        ])
    }

    func testTheLastPageHasNoCursor() async throws {
        for cursor in ["", #", "next_cursor": null"#, #", "next_cursor": """#] {
            let last = Answer.success(#"{"plays": [\#(playFirst)]\#(cursor)}"#)
            let (streams, server) = try makeStreams(last, last)
            let read = try await ids(streams.plays())
            XCTAssertEqual(read, [first], cursor)
            XCTAssertEqual(server.fields.count, 1, cursor)
            let page = try await streams.playsPage()
            XCTAssertNil(page.nextCursor, cursor)
        }
    }

    func testEachLoopStartsFromTheBeginning() async throws {
        let (streams, server) = try makeStreams(
            .page(playFirst, cursor: #""one""#), .page(playSecond, cursor: #""two""#),
            .page(playFirst, cursor: #""one""#), .page(playSecond)
        )
        let plays = try streams.plays()
        for try await play in plays where play.playID == second { break }
        let read = try await ids(plays)
        XCTAssertEqual(read, [first, second])
        let sent = ["order": "asc", "limit": "100"], next = ["cursor": "one", "limit": "100"]
        XCTAssertEqual(server.fields, [sent, next, sent, next])
    }

    func testAfterAnErrorTheSamePageIsAskedForAgain() async throws {
        let (streams, server) = try makeStreams(
            .error(19), .page(playFirst, cursor: #""one""#), .error(19), .webPage, .page(playSecond, cursor: #""two""#), .page(playThird)
        )
        var plays = try streams.plays().makeAsyncIterator()
        var read: [String] = []
        for _ in 0..<7 {
            do {
                read.append(try await plays.next()?.playID ?? "the end")
            } catch AudDError.api(let detail) {
                read.append("\(detail.errorCode)")
            } catch AudDError.serializationError {
                read.append("a web page")
            }
        }
        XCTAssertEqual(read, ["19", first, "19", "a web page", second, third, "the end"])
        let sent = ["order": "asc", "limit": "100"], next = ["cursor": "one", "limit": "100"]
        XCTAssertEqual(server.fields, [sent, sent, next, next, next, ["cursor": "two", "limit": "100"]])
    }

    func testACancelledTaskEndsTheLoop() async throws {
        let (streams, server) = try makeStreams(.page(playFirst, playSecond, cursor: #""one""#), .page(playThird))
        let plays = try streams.plays()
        let read = await Task { () -> [String] in
            var read: [String] = []
            do {
                for try await play in plays {
                    read.append(play.playID ?? "")
                    cancelCurrentTask()
                }
                read.append("the end")
            } catch {
                read.append("\(type(of: error))")
            }
            return read
        }.value
        XCTAssertEqual(read, [first, "CancellationError"])
        XCTAssertEqual(server.fields.count, 1)
    }

    func testACancelledTaskCancelsItsRequest() async throws {
        for call in calls() {
            HangingURLProtocol.reset()
            let audd = try AudD(apiToken: "test-token", urlSession: hangingSession())
            let task = Task { try await call.run(audd.streams) }
            let sent = await waitUntil { HangingURLProtocol.startedCount >= 1 }
            XCTAssertTrue(sent, call.name)
            task.cancel()
            let result = await task.result
            XCTAssertThrowsError(try result.get(), call.name) { XCTAssertTrue($0 is CancellationError, "\(call.name): \($0)") }
            let stopped = await waitUntil { HangingURLProtocol.stoppedCount >= 1 }
            XCTAssertTrue(stopped, call.name)
            XCTAssertEqual(HangingURLProtocol.startedCount, 1, "\(call.name) isn't retried")
            await audd.close()
        }
    }

    func testEachPageIsAskedForWithTheCurrentToken() async throws {
        let audd = try AudD(apiToken: "test-token", urlSession: mockSession())
        let server = HistoryServer([.page(playFirst, cursor: #""one""#), .page(playSecond)])
        var plays = try audd.streams.plays().makeAsyncIterator()
        _ = try await plays.next()
        try await audd.setApiToken("new-token")
        _ = try await plays.next()
        XCTAssertEqual(server.tokens, ["test-token", "new-token"])
        await audd.close()
    }

    // MARK: - Long ranges

    func testARangeOfMoreThan91DaysIsSplit() async throws {
        // How long the range is, and after how many days its parts begin.
        let ranges: [(TimeInterval, [Int])] = [
            (5, [0]),
            (90 * day + 5, [0]),
            (91 * day, [0]),
            (91 * day + 1, [0, 90]),
            (180 * day + 5, [0, 90]),
            (181 * day, [0, 90]),
            (181 * day + 1, [0, 90, 180]),
            (400 * day, [0, 90, 180, 270, 360]),
        ]
        for (length, days) in ranges {
            for order in ["asc", "desc"] {
                for to in [start + length, nil] {
                    var parts: [[String: String]] = []
                    for (i, began) in days.enumerated() {
                        var part = ["radio_id": "7,8", "order": order, "limit": "100"]
                        part["from_time"] = "\(1_797_724_800 + began * 86_400)"
                        part["to_time"] = i + 1 < days.count ? "\(1_797_724_800 + days[i + 1] * 86_400)"
                            : to.map { "\(Int($0.timeIntervalSince1970))" }
                        parts.append(part)
                    }
                    if order == "desc" { parts.reverse() }

                    var (streams, server) = try makeStreams(.page(), .page(), .page(), .page(), .page())
                    // With an end, the clock doesn't matter.
                    streams.now = { to == nil ? start + length : start }
                    _ = try await ids(streams.plays(radioIDs: [7, 8], from: start, to: to, order: order))
                    XCTAssertEqual(server.fields, parts, "\(length) seconds, \(order), until \(String(describing: to))")
                }
            }
        }
    }

    func testThePartsOfALongRangeAreReadOneAfterAnother() async throws {
        let (streams, server) = try makeStreams(.page(playFirst, cursor: #""one""#), .page(), .page(), .page(playSecond))
        let read = try await ids(streams.plays(from: start, to: start + 200 * day, extraParameters: ["new": "1"]))
        XCTAssertEqual(read, [first, second], "a part without plays isn't the end")
        XCTAssertEqual(server.fields, [
            ["from_time": "1797724800", "to_time": "1805500800", "order": "asc", "limit": "100", "new": "1"],
            ["cursor": "one", "limit": "100", "new": "1"],
            ["from_time": "1805500800", "to_time": "1813276800", "order": "asc", "limit": "100", "new": "1"],
            ["from_time": "1813276800", "to_time": "1815004800", "order": "asc", "limit": "100", "new": "1"],
        ])
    }

    func testWithoutAnEndEachLoopGoesUntilNow() async throws {
        var (streams, server) = try makeStreams(.page(), .page(), .page())
        let clock = Clock(start + 91 * day)
        streams.now = { clock.now }
        let plays = try streams.plays(from: start)
        _ = try await ids(plays)
        XCTAssertEqual(server.fields.count, 1)
        clock.now += 1
        _ = try await ids(plays)
        XCTAssertEqual(server.fields.count, 3)
    }

    func testOnlyPlaysSplitsARange() async throws {
        for call in calls(to: start + 200 * day) where call.name != "plays" {
            let (streams, server) = try makeStreams(good(call))
            try await call.run(streams)
            XCTAssertEqual(server.fields.map { $0["to_time"] }, ["1815004800"], call.name)
        }
    }

    // MARK: - Answers in another form

    func testAPageInAnotherForm() async throws {
        let odd = #"""
            {"play_id": 5, "start_time": "1797762703", "radio_id": "7", "timestamp": 1, "play_length": "long", "new_field": {"a": 1},
             "results": ["no song", {"score": "87", "artist": 50, "title": ["x"], "timecode": "00:09"}]}
            """#
        let (streams, _) = try makeStreams(
            .success(#"{"plays": ["no play", 5, null, [], \#(odd), {"play_id": "pl_1"}], "next_cursor": 5, "total": 2}"#),
            .success(#"{"plays": "none", "next_cursor": {}}"#), .success("null"), .success(#"["x"]"#), .success(#""x""#)
        )
        let page = try await streams.playsPage()
        XCTAssertEqual(page.nextCursor, "5")
        XCTAssertEqual(page.extras, ["total": AnyCodable(2)])
        XCTAssertEqual(page.plays.map(\.playID), ["5", "pl_1"], "what isn't an object is skipped")

        let play = page.plays[0]
        XCTAssertEqual(play.startTime, 1_797_762_703)
        XCTAssertEqual(play.radioID, 7)
        XCTAssertEqual(play.timestamp, "1")
        XCTAssertNil(play.playLength)
        XCTAssertEqual(play.song.score, 87)
        XCTAssertEqual(play.song.artist, "50")
        XCTAssertNil(play.song.title)
        XCTAssertEqual(play.song.extras, ["timecode": AnyCodable("00:09")])
        XCTAssertEqual(play.extras, ["new_field": AnyCodable(["a": AnyCodable(1)])])

        let withoutSong = page.plays[1]
        XCTAssertNil(withoutSong.startTime)
        XCTAssertNil(withoutSong.song.artist)
        XCTAssertNil(withoutSong.song.title)
        XCTAssertNil(withoutSong.match.song, "as in a callback without a song")
        XCTAssertEqual(withoutSong.alternatives, [])

        for _ in 0..<4 {
            let page = try await streams.playsPage()
            XCTAssertEqual(page.plays, [])
            XCTAssertNil(page.nextCursor)
        }
    }

    func testAReportHasTypedRows() async throws {
        let (streams, _) = try makeStreams(.success(reportRows))
        let rows = try await streams.report(from: start, to: end)
        XCTAssertEqual(rows.map(\.radioID), [7, 7, 8])
        XCTAssertEqual(rows.map(\.date), ["2026-12-20", "2026-12-20", "2026-12-20"])
        XCTAssertEqual(rows.map(\.artist), ["Alan Walker, A$AP Rocky", "", "Alan Walker, A$AP Rocky"])
        XCTAssertEqual(rows.map(\.title), ["Live Fast (PUBGM)", "", "Live Fast (PUBGM)"])
        XCTAssertEqual(rows.map(\.album), ["Live Fast (PUBGM)", "", "Live Fast (PUBGM)"])
        XCTAssertEqual(rows.map(\.label), ["MER Recordings", "", "MER Recordings"])
        XCTAssertEqual(rows.map(\.isrc), ["", "", "NOG841903010"])
        XCTAssertEqual(rows.map(\.upc), ["", "", "886447859193"])
        XCTAssertEqual(rows.map(\.audioID), [nil, 146, nil])
        XCTAssertEqual(rows.map(\.plays), [14, 2, 3])
        XCTAssertEqual(rows.map(\.playLength), [1554, 374, 0])
        XCTAssertEqual(rows.map(\.extras), [[:], [:], [:]])
    }

    func testAReportInAnotherForm() async throws {
        let (streams, _) = try makeStreams(
            .success(#"{"rows": [{"artist": "A", "upc": 886447859193, "plays": "3", "play_length": null, "new_field": 1}, "no row", null, {}]}"#),
            .success(#"{"rows": "none"}"#), .success("{}"), .success("null"), .success("[]")
        )
        let rows = try await streams.report(from: start, to: end, groupBy: "song")
        XCTAssertEqual(rows.count, 2, "what isn't an object is skipped")
        XCTAssertEqual(rows[0].artist, "A")
        XCTAssertEqual(rows[0].upc, "886447859193")
        XCTAssertEqual(rows[0].plays, 3)
        XCTAssertEqual(rows[0].extras, ["new_field": AnyCodable(1)])
        XCTAssertNil(rows[1].radioID)
        XCTAssertNil(rows[1].date)
        XCTAssertNil(rows[1].audioID)
        XCTAssertEqual([rows[1].artist, rows[1].title, rows[1].album, rows[1].label, rows[1].isrc, rows[1].upc], ["", "", "", "", "", ""])
        XCTAssertEqual([rows[0].playLength, rows[1].plays, rows[1].playLength], [0, 0, 0])
        for _ in 0..<4 {
            let rows = try await streams.report(from: start, to: end)
            XCTAssertEqual(rows, [])
        }
    }

    // MARK: - The report as a file

    func testAReportFileHasTheBytesAndTheName() async throws {
        let (streams, _) = try makeStreams(
            .file(csv, disposition: #"attachment; filename="audd-airplay-20261220-20261220.csv""#),
            .file(xlsx, type: xlsxType, disposition: #"attachment; filename="audd-airplay-20261220-20261220.xlsx""#)
        )
        let text = try await streams.reportFile(from: start, to: end, format: "csv")
        XCTAssertEqual(text.content, csv)
        XCTAssertEqual(text.filename, "audd-airplay-20261220-20261220.csv")
        let workbook = try await streams.reportFile(from: start, to: end, format: "xlsx")
        XCTAssertEqual(workbook.content, xlsx)
        XCTAssertEqual(workbook.filename, "audd-airplay-20261220-20261220.xlsx")
    }

    func testAFileNameHasNoFolder() async throws {
        let names: [(String?, String)] = [
            ("attachment; filename=plays.csv; size=5", "plays.csv"),
            (#"attachment; filename="../../etc/plays.csv""#, "plays.csv"),
            (#"attachment; filename="C:\Users\plays.csv""#, "plays.csv"),
            ("attachment; filename=\"etc/\u{301}plays.csv\"", "\u{301}plays.csv"),
            (#"attachment; filename="..""#, "audd-airplay.csv"),
            (#"attachment; filename="folder/. . ""#, "audd-airplay.csv"),
            (#"attachment; filename="""#, "audd-airplay.csv"),
            ("attachment", "audd-airplay.csv"),
            (nil, "audd-airplay.csv"),
        ]
        for (disposition, name) in names {
            let (streams, _) = try makeStreams(.file(csv, disposition: disposition))
            let file = try await streams.reportFile(from: start, to: end, format: "csv")
            XCTAssertEqual(file.filename, name, disposition ?? "no header")
        }
        let (streams, _) = try makeStreams(.file(xlsx, type: xlsxType))
        let file = try await streams.reportFile(from: start, to: end, format: "xlsx")
        XCTAssertEqual(file.filename, "audd-airplay.xlsx")
    }

    func testAPrintedFileDoesNotShowItsContent() async throws {
        let (streams, _) = try makeStreams(.file(Data(repeating: 65, count: 5000)))
        let file = try await streams.reportFile(from: start, to: end, format: "csv")
        for text in ["\(file)", String(reflecting: file)] {
            XCTAssertTrue(text.contains("5000 bytes"), text)
            XCTAssertLessThan(text.count, 200)
        }
    }

    func testAnAnswerThatIsNoFileIsAnError() async throws {
        let withoutType = Answer.file(csv, type: nil)
        for (answer, raw) in [(Answer.success(reportRows), "MER Recordings"), (.webPage, "Sign in"), (withoutType, "Army of Me")] {
            let (streams, server) = try makeStreams(answer)
            let error = await failure { _ = try await streams.reportFile(from: start, to: end, format: "csv") }
            guard case .serializationError(_, let rawText) = error else { return XCTFail("\(raw): \(String(describing: error))") }
            XCTAssertTrue(rawText.contains(raw), rawText)
            XCTAssertEqual(server.fields.count, 1)
        }
        let (streams, _) = try makeStreams(.file(csv, status: 403))
        let error = await failure { _ = try await streams.reportFile(from: start, to: end, format: "csv") }
        guard case .serverError(403, _, _, _) = error else { return XCTFail(String(describing: error)) }
    }

    // MARK: - Errors, retries, time limits

    func testErrorsOfTheAPI() async throws {
        for call in calls() {
            let (streams, server) = try makeStreams(.error(612, "at most 92 days"), .error(613))
            let error = await failure { try await call.run(streams) }
            guard case .api(let detail) = error else { return XCTFail("\(call.name): \(String(describing: error))") }
            XCTAssertEqual(detail.errorCode, 612, call.name)
            XCTAssertEqual(detail.kind, .invalidRequest, call.name)
            XCTAssertEqual(detail.message, "at most 92 days", call.name)
            XCTAssertEqual(server.fields.count, 1, call.name)
        }
        XCTAssertEqual(auddErrorKind(forCode: 613), .rateLimit)
    }

    func testEachAttemptHasTheTimeOfItsMethod() async throws {
        for call in calls() {
            // The session of `makeStreams` has a limit of 5 seconds.
            let (streams, server) = try makeStreams(
                maxRetries: 4, Answer(status: 503), .json("{}", status: 429), Answer(failure: .networkConnectionLost), good(call)
            )
            try await call.run(streams)
            XCTAssertEqual(server.timeouts, Array(repeating: call.name.hasPrefix("plays") ? 90 : 150, count: 4), call.name)
            XCTAssertEqual(Set(server.fields).count, 1, call.name)
        }
        for call in calls() {
            let (streams, server) = try makeStreams(Answer(status: 503), Answer(status: 503), Answer(status: 503))
            let error = await failure { try await call.run(streams) }
            guard case .serverError(503, _, _, _) = error else { return XCTFail("\(call.name): \(String(describing: error))") }
            XCTAssertEqual(server.fields.count, 3, call.name)
        }
    }

    /// On Apple's systems, a session's own limits also end a request that has more time.
    func testTheMethodsUseASessionWithEnoughTime() async throws {
        XCTAssertGreaterThanOrEqual(HTTPRequestTimeouts.history.connect, 150)
        XCTAssertGreaterThanOrEqual(HTTPRequestTimeouts.history.resource, 150)
        for call in calls() {
            let server = HistoryServer([good(call)])
            let streams = Streams(
                http: HTTPClient(apiToken: "standard", urlSession: mockSession()),
                longpollHTTP: HTTPClient(apiToken: "longpoll", urlSession: mockSession()),
                historyHTTP: HTTPClient(apiToken: "history", urlSession: mockSession()),
                apiBase: AudD.apiBase,
                readPolicy: RetryPolicy(retryClass: .read),
                mutatingPolicy: RetryPolicy(retryClass: .mutating)
            )
            try await call.run(streams)
            XCTAssertEqual(server.tokens, ["history"], call.name)
        }
    }

    func testAClosedClientSendsNothing() async throws {
        // Nobody listens on this port.
        let audd = try AudD(apiToken: "test-token", maxRetries: 1, apiBase: URL(string: "http://127.0.0.1:9")!)
        await audd.close()
        for call in calls() {
            let error = await failure { try await call.run(audd.streams) }
            guard case .connection(_, let underlying) = error else { return XCTFail("\(call.name): \(String(describing: error))") }
            XCTAssertTrue(underlying is ClientClosedError, call.name)
        }
    }

    func testNoEvents() async throws {
        let collector = EventCollector()
        let audd = try AudD(apiToken: "test-token", urlSession: mockSession(), onEvent: { collector.append($0) })
        for call in calls() {
            _ = HistoryServer([good(call)])
            try await call.run(audd.streams)
        }
        XCTAssertEqual(collector.snapshot().count, 0, "as for the other stream methods")
        await audd.close()
    }
}
