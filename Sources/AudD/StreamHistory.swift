// Stored plays and airplay reports: `plays`, `playsPage`, `report` and
// `reportFile` of `audd.streams`.
import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// For one request. The API gives up after 1 minute.
private let playsTimeout: TimeInterval = 90

private let day: TimeInterval = 86_400

extension Streams {
    /// All the plays of your streams in a time range, one after another.
    ///
    /// AudD stores the plays of all streams for 13 months, if the account has a
    /// callback URL (the first ones are from December 19, 2026). The pages are
    /// requested while you read, and each loop starts from the beginning.
    ///
    /// ```swift
    /// let start = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!
    /// let end = ISO8601DateFormatter().date(from: "2026-12-21T00:00:00Z")!
    /// for try await play in try audd.streams.plays(radioIDs: [7], from: start, to: end) {
    ///     print(play.timestamp ?? "", play.song.artist ?? "", "—", play.song.title ?? "")
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - radioIDs: the streams. All of your streams by default, also the
    ///     ones you've deleted.
    ///   - from: plays that started at this time or later. 24 hours before `to`
    ///     by default. The range can be of any length.
    ///   - to: plays that started before this time. Now by default.
    ///   - order: `"asc"` for the oldest plays first, `"desc"` for the newest.
    ///   - pageSize: how many plays each request asks for, up to 1000. A larger
    ///     number is faster, but if your callbacks have data from Apple Music
    ///     or Spotify, 1000 plays can be 12 MB.
    ///   - extraParameters: additional form fields the typed params don't
    ///     cover. Typed params (`radio_id`, `from_time`, `to_time`, `order`,
    ///     `limit`) win on collision.
    public func plays(
        radioIDs: [Int]? = nil,
        from: Date? = nil,
        to: Date? = nil,
        order: String = "asc",
        pageSize: Int = 100,
        extraParameters: [String: String]? = nil
    ) throws -> StreamPlays {
        let start = try wholeSeconds(from, "from")
        let end = try wholeSeconds(to, "to")
        // Such a range is a mistake, and it would be thousands of requests.
        if let start, (end ?? now().timeIntervalSince1970) - start > 36_525 * day {
            throw AudDError.invalidArgument(
                "The time range is more than 100 years long. Leave `to` out to get all plays until now. " +
                "Divide a time in milliseconds by 1000 for Date(timeIntervalSince1970:)."
            )
        }
        return StreamPlays(streams: self, start: start, end: end, fields: requestFields(extraParameters, [
            "radio_id": try radioIDField(radioIDs),
            "order": order,
            "limit": String(pageSize),
        ]))
    }

    /// One page of the plays of your streams. See
    /// ``plays(radioIDs:from:to:order:pageSize:extraParameters:)``, which gets
    /// all the pages.
    ///
    /// - Parameters:
    ///   - radioIDs: the streams. All of your streams by default.
    ///   - from: plays that started at this time or later. 24 hours before `to`
    ///     by default. The range can be up to 93 days long here.
    ///   - to: plays that started before this time. Now by default.
    ///   - order: `"asc"` for the oldest plays first (the default), `"desc"`
    ///     for the newest.
    ///   - limit: how many plays you want on the page, up to 1000. 100 by default.
    ///   - cursor: for the next page, the ``StreamPlaysPage/nextCursor`` of the
    ///     page before it.
    ///   - extraParameters: additional form fields the typed params don't
    ///     cover. Typed params (`radio_id`, `from_time`, `to_time`, `order`,
    ///     `limit`, `cursor`) win on collision.
    public func playsPage(
        radioIDs: [Int]? = nil,
        from: Date? = nil,
        to: Date? = nil,
        order: String? = nil,
        limit: Int? = nil,
        cursor: String? = nil,
        extraParameters: [String: String]? = nil
    ) async throws -> StreamPlaysPage {
        return try await requestPlays(requestFields(extraParameters, [
            "radio_id": try radioIDField(radioIDs),
            "from_time": timeField(try wholeSeconds(from, "from")),
            "to_time": timeField(try wholeSeconds(to, "to")),
            "order": order,
            "limit": limit.map { String($0) },
            "cursor": cursor,
        ]))
    }

    fileprivate func requestPlays(_ fields: [String: String]) async throws -> StreamPlaysPage {
        let result = try await post(
            "getStreamPlays", fields: fields, policy: readPolicy, http: historyHTTP, timeout: playsTimeout
        )
        return try decode(StreamPlaysPage.self, from: result as? [String: Any] ?? [:])
    }

    /// How often each song was played, as rows.
    ///
    /// - Parameters:
    ///   - from: plays that started at this time or later.
    ///   - to: plays that started before this time. The range can be up to 93
    ///     days long.
    ///   - radioIDs: the streams. All of your streams by default.
    ///   - groupBy: `"stream,song,day"` (the default), `"stream,song"`,
    ///     `"song,day"`, or `"song"`.
    ///   - timezone: the time zone for the days, for example
    ///     `"Europe/Berlin"`. `"UTC"` by default.
    ///   - extraParameters: additional form fields the typed params don't
    ///     cover. Typed params (`from_time`, `to_time`, `radio_id`,
    ///     `group_by`, `timezone`) win on collision.
    public func report(
        from: Date,
        to: Date,
        radioIDs: [Int]? = nil,
        groupBy: String? = nil,
        timezone: String? = nil,
        extraParameters: [String: String]? = nil
    ) async throws -> [StreamReportRow] {
        let fields = try reportFields(from, to, radioIDs, groupBy, timezone, extraParameters)
        let result = try await post("getStreamReport", fields: fields, policy: readPolicy, http: historyHTTP)
        let rows = (result as? [String: Any])?["rows"] as? [Any] ?? []
        return try rows.compactMap { $0 as? [String: Any] }.map { try decode(StreamReportRow.self, from: $0) }
    }

    /// The same report as ``report(from:to:radioIDs:groupBy:timezone:extraParameters:)``
    /// as a CSV or Excel file.
    ///
    /// ```swift
    /// let file = try await audd.streams.reportFile(from: start, to: end, format: "xlsx")
    /// try file.content.write(to: URL(fileURLWithPath: file.filename))
    /// ```
    ///
    /// - Parameters:
    ///   - format: `"csv"` or `"xlsx"`.
    ///   - extraParameters: additional form fields the typed params don't
    ///     cover. Typed params (`from_time`, `to_time`, `format`, `radio_id`,
    ///     `group_by`, `timezone`) win on collision.
    public func reportFile(
        from: Date,
        to: Date,
        format: String,
        radioIDs: [Int]? = nil,
        groupBy: String? = nil,
        timezone: String? = nil,
        extraParameters: [String: String]? = nil
    ) async throws -> StreamReportFile {
        let fields = try reportFields(from, to, radioIDs, groupBy, timezone, extraParameters)
            .merging(["format": format]) { $1 }
        return try await withRetry(policy: readPolicy) {
            let (data, response) = try await historyHTTP.sendURLEncoded(url: endpoint("getStreamReport"), fields: fields)
            if let file = StreamReportFile(data, response as? HTTPURLResponse, format: format) {
                return .success(file)
            }
            let envelope = HTTPResponseEnvelope.parse(data: data, response: response)
            if shouldRetryStatus(envelope.httpStatus, retryClass: readPolicy.retryClass) {
                return .retryable(status: envelope.httpStatus, rawText: envelope.rawText, requestID: envelope.requestID)
            }
            _ = try decodeOrThrow(envelope)
            throw AudDError.serializationError(message: "Expected a \(format) file, got JSON", rawText: envelope.rawText)
        }
    }
}

/// The plays in a time range. Read them with `for try await`.
///
/// The first request is sent when you read the first play. If a request fails,
/// its error ends the loop. An iterator that you use yourself asks for the same
/// page again when you call `next()` after an error.
public struct StreamPlays: AsyncSequence, Sendable {
    public typealias Element = StreamPlay

    let streams: Streams
    let start: TimeInterval?
    let end: TimeInterval?
    /// The form fields of a first request, without the times.
    let fields: [String: String]

    public func makeAsyncIterator() -> AsyncIterator {
        var requests: [[String: String]] = []
        var start = self.start
        let last = end ?? streams.now().timeIntervalSince1970
        // One request can ask for at most 93 days. The last part is always
        // longer than a day: if the clock here is a bit fast, a short one could
        // begin in the API's future.
        while let begin = start, last - begin > 91 * day {
            start = begin + 90 * day
            requests.append(requestFields(fields, ["from_time": timeField(begin), "to_time": timeField(start)]))
        }
        requests.append(requestFields(fields, ["from_time": timeField(start), "to_time": timeField(end)]))
        if fields["order"] == "desc" { requests.reverse() }
        return AsyncIterator(streams: streams, requests: requests)
    }

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        let streams: Streams
        /// The next request for each part of the range that isn't done.
        var requests: [[String: String]]
        /// The rest of the current page.
        var plays = [StreamPlay]().makeIterator()

        public mutating func next() async throws -> StreamPlay? {
            while true {
                try Task.checkCancellation()
                if let play = plays.next() { return play }
                guard let request = requests.first else { return nil }
                let page = try await streams.requestPlays(request)
                if let cursor = page.nextCursor {
                    requests[0] = nextPageFields(request, cursor)
                } else {
                    requests.removeFirst()
                }
                plays = page.plays.makeIterator()
            }
        }
    }
}

/// An airplay report as a CSV or Excel file.
public struct StreamReportFile: Sendable, Equatable {
    public let content: Data

    /// A name for the file, for example `audd-airplay-20261201-20261231.csv`.
    /// It never has a folder.
    public let filename: String

    /// `nil` if the answer isn't a file. An error of the API is JSON.
    init?(_ content: Data, _ response: HTTPURLResponse?, format: String) {
        let type = response?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard let response, response.statusCode < AudDErrorCodes.httpClientErrorFloor,
              !type.isEmpty, !type.hasPrefix("application/json"), !type.hasPrefix("text/html")
        else { return nil }
        self.content = content

        let disposition = response.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let path = disposition.range(of: #"(?<=filename="?)[^";]+"#, options: .regularExpression).map { disposition[$0] }
        let name = path?.components(separatedBy: CharacterSet(charactersIn: #"/\"#)).last?
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ")) ?? ""
        self.filename = name.isEmpty ? "audd-airplay.\(format)" : name
    }
}

// MARK: - Form fields

/// The form fields of a request: the typed ones that have a value, and the
/// extra ones with other names.
private func requestFields(_ extra: [String: String]?, _ typed: [String: String?]) -> [String: String] {
    return (extra ?? [:]).merging(typed.compactMapValues { $0 }) { $1 }
}

/// The form fields for the next page. Its cursor stands for the streams, the
/// times and the order.
private func nextPageFields(_ fields: [String: String], _ cursor: String) -> [String: String] {
    return fields
        .filter { !["radio_id", "from_time", "to_time", "order"].contains($0.key) }
        .merging(["cursor": cursor]) { $1 }
}

private func reportFields(
    _ from: Date, _ to: Date, _ radioIDs: [Int]?, _ groupBy: String?, _ timezone: String?, _ extra: [String: String]?
) throws -> [String: String] {
    return requestFields(extra, [
        "from_time": timeField(try wholeSeconds(from, "from")),
        "to_time": timeField(try wholeSeconds(to, "to")),
        "radio_id": try radioIDField(radioIDs),
        "group_by": groupBy,
        "timezone": timezone,
    ])
}

private func radioIDField(_ radioIDs: [Int]?) throws -> String? {
    guard let radioIDs else { return nil }
    guard !radioIDs.isEmpty else {
        throw AudDError.invalidArgument("radioIDs is empty. Leave it out to ask for all of your streams.")
    }
    return radioIDs.map { String($0) }.joined(separator: ",")
}

/// `date` in seconds since 1970, rounded down. A date can also hold no number
/// at all, or one that would stop the program in ``timeField(_:)``.
private func wholeSeconds(_ date: Date?, _ name: String) throws -> TimeInterval? {
    guard let seconds = date?.timeIntervalSince1970.rounded(.down) else { return nil }
    guard Int64(exactly: seconds) != nil else {
        throw AudDError.invalidArgument("`\(name)` is not a valid time: \(seconds) seconds since 1970.")
    }
    return seconds
}

private func timeField(_ seconds: TimeInterval?) -> String? {
    return seconds.map { String(Int64($0)) }
}
