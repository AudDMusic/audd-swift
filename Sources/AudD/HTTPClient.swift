// HTTP transport. URLSession-based; no third-party dependencies. Uses
// async/await throughout. The body of an upload is built in memory, and for a
// large file in a temporary file: URLSession can send a body from the disk only
// if the file has all of it, and a body from a stream has no Content-Length.
//
// HTTPClient lifetime: the `URLSession` is owned by the client (constructed once)
// and invalidated on `close()`/deinit. Users may inject a custom `URLSession`
// for proxy/mTLS scenarios.
//
// `@preconcurrency import` for Foundation — see AudD.swift for the rationale.
@preconcurrency import Foundation

#if canImport(FoundationNetworking)
// Linux's Foundation splits URLSession into FoundationNetworking.
import FoundationNetworking
#endif

struct HTTPRequestTimeouts: Sendable {
    let connect: TimeInterval
    let resource: TimeInterval

    static let standard = HTTPRequestTimeouts(connect: 30.0, resource: 60.0)
    static let enterprise = HTTPRequestTimeouts(connect: 30.0, resource: 3600.0)
    /// The server holds a longpoll request open for up to 120 seconds, so the
    /// session's idle and resource limits leave room for the longest hold plus
    /// ``longpollRequestMargin``. Each request also sets its own
    /// `timeoutInterval` from the poll's `timeout`.
    static let longpoll = HTTPRequestTimeouts(connect: 135.0, resource: 150.0)
    /// For stored plays and airplay reports. The API gives up on a report after
    /// 2 minutes.
    static let history = HTTPRequestTimeouts(connect: 150.0, resource: 150.0)
    /// For a custom catalog. The API can take a minute to answer an upload, and
    /// the file has to get there first.
    static let catalog = HTTPRequestTimeouts(connect: 300.0, resource: 300.0)
}

/// Seconds a longpoll request waits beyond the poll's own `timeout` before the
/// SDK gives up on it.
let longpollRequestMargin: TimeInterval = 15.0

/// The `timeoutInterval` for one longpoll request that asks the server to hold
/// it for `timeout` seconds.
func longpollRequestTimeout(_ timeout: Int) -> TimeInterval {
    return TimeInterval(max(timeout, 0)) + longpollRequestMargin
}

struct HTTPResponseEnvelope: @unchecked Sendable {
    /// Parsed JSON object (top-level dict), or nil if the body wasn't a JSON object.
    let jsonBody: [String: Any]?
    let httpStatus: Int
    let requestID: String?
    let rawText: String

    static func parse(data: Data, response: URLResponse) -> HTTPResponseEnvelope {
        let httpResponse = response as? HTTPURLResponse
        let status = httpResponse?.statusCode ?? 0
        let raw = String(data: data, encoding: .utf8) ?? ""
        var requestID: String?
        if let headers = httpResponse?.allHeaderFields {
            for (k, v) in headers {
                if let key = k as? String, key.lowercased() == "x-request-id" {
                    requestID = v as? String
                    break
                }
            }
        }
        let bodyJSON: [String: Any]?
        if let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] {
            bodyJSON = parsed
        } else {
            bodyJSON = nil
        }
        return HTTPResponseEnvelope(jsonBody: bodyJSON, httpStatus: status, requestID: requestID, rawText: raw)
    }
}

final class HTTPClient: @unchecked Sendable {
    private var _apiToken: String
    private let tokenLock = NSLock()
    private let session: ManagedSession
    private let timeouts: HTTPRequestTimeouts
    /// `close()` cancels requests still running instead of letting them finish.
    private let cancelsOnClose: Bool

    init(
        apiToken: String,
        timeouts: HTTPRequestTimeouts = .standard,
        urlSession: URLSession? = nil,
        cancelsOnClose: Bool = false
    ) {
        self._apiToken = apiToken
        self.timeouts = timeouts
        self.session = ManagedSession(urlSession: urlSession, timeouts: timeouts)
        self.cancelsOnClose = cancelsOnClose
    }

    /// Snapshot the current token for use in a single request. Holding the
    /// lock only across the read keeps `setApiToken` non-blocking for callers.
    var apiToken: String {
        tokenLock.lock(); defer { tokenLock.unlock() }
        return _apiToken
    }

    /// Update the api_token used for subsequent requests. In-flight requests
    /// continue with whatever token they snapshotted.
    func setApiToken(_ newToken: String) {
        tokenLock.lock(); defer { tokenLock.unlock() }
        _apiToken = newToken
    }

    func close() {
        session.close(cancelRunning: cancelsOnClose)
    }

    deinit {
        close()
    }

    /// POST `multipart/form-data`. `prepared.formFields` always becomes form text
    /// fields; we add `api_token` automatically. `prepared.filePart` (if present)
    /// becomes the `file` part.
    func postForm(url: URL, prepared: PreparedRequest) async throws -> HTTPResponseEnvelope {
        let boundary = "----AudDSwiftBoundary-\(UUID().uuidString)"
        var fields = prepared.formFields
        fields["api_token"] = apiToken

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(UserAgent.string(), forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeouts.resource

        var filePart = prepared.filePart
        if let file = filePart?.largeFile {
            let empty = makeMultipartBody(fields: fields, filePart: filePart, boundary: boundary)
            let end = multipartEnd(boundary: boundary)
            if let body = try? await writeUpload(start: empty.dropLast(end.count), file: file, end: end) {
                defer { try? FileManager.default.removeItem(at: body.deletingLastPathComponent()) }
                let (data, response) = try await performDataTask(session: session, request: request, bodyFile: body)
                return HTTPResponseEnvelope.parse(data: data, response: response)
            }
            // There's no room for the temporary file, for example: send it from the memory.
            filePart?.data = try readFile(file)
        }
        request.httpBody = makeMultipartBody(fields: fields, filePart: filePart, boundary: boundary)

        let (data, response) = try await dataTask(request: request)
        return HTTPResponseEnvelope.parse(data: data, response: response)
    }

    /// POST `application/x-www-form-urlencoded`. Used for streams management.
    /// Without a `timeout`, the client's own limit counts.
    func postURLEncoded(url: URL, fields: [String: String], timeout: TimeInterval? = nil) async throws -> HTTPResponseEnvelope {
        let (data, response) = try await sendURLEncoded(url: url, fields: fields, timeout: timeout)
        return HTTPResponseEnvelope.parse(data: data, response: response)
    }

    /// The same for an answer that can be a file.
    func sendURLEncoded(url: URL, fields: [String: String], timeout: TimeInterval? = nil) async throws -> (Data, URLResponse) {
        var allFields = fields
        allFields["api_token"] = apiToken
        let body = urlEncodedBody(fields: allFields)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(UserAgent.string(), forHTTPHeaderField: "User-Agent")
        request.httpBody = body.data(using: .utf8)
        request.timeoutInterval = timeout ?? timeouts.resource
        return try await dataTask(request: request)
    }

    /// GET without the api_token. Used for longpoll, which the category alone
    /// authorizes, so the token never appears in the URL.
    func get(url: URL, params: [String: String], timeout: TimeInterval) async throws -> HTTPResponseEnvelope {
        let request = makeGETRequest(url: url, params: params, timeout: timeout)
        let (data, response) = try await performDataTask(session: session, request: request)
        return HTTPResponseEnvelope.parse(data: data, response: response)
    }

    private func dataTask(request: URLRequest) async throws -> (Data, URLResponse) {
        return try await performDataTask(session: session, request: request)
    }
}

extension HTTPClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "HTTPClient(api_token: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["apiToken": "<redacted>"], displayStyle: .class)
    }
}

/// Build a GET request with `params` in the query string and an explicit
/// `timeoutInterval`.
func makeGETRequest(url: URL, params: [String: String], timeout: TimeInterval) -> URLRequest {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    components.queryItems = params
        .sorted { $0.key < $1.key }
        .map { URLQueryItem(name: $0.key, value: $0.value) }
    let finalURL = components.url ?? url

    var request = URLRequest(url: finalURL)
    request.httpMethod = "GET"
    request.setValue(UserAgent.string(), forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = timeout
    return request
}

/// A `URLSession` plus whether the SDK created it. A session the SDK created
/// is invalidated on `close()`, after which it refuses new requests (Foundation
/// traps on a task created in an invalidated session).
final class ManagedSession: @unchecked Sendable {
    let session: URLSession
    private let ownsSession: Bool
    private let lock = NSLock()
    private var closed = false

    init(urlSession: URLSession?, timeouts: HTTPRequestTimeouts) {
        if let urlSession {
            self.session = urlSession
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = timeouts.connect
            config.timeoutIntervalForResource = timeouts.resource
            // Answers aren't cached. On Linux, cancelling a task while Foundation looks
            // for a cached answer can also end the program.
            config.urlCache = nil
            #if canImport(FoundationNetworking)
            self.session = URLSession(configuration: config, delegate: SentOnce(), delegateQueue: nil)
            #else
            self.session = URLSession(configuration: config)
            #endif
            self.ownsSession = true
        }
    }

    /// Whether a request that ends as cancelled, although its caller hasn't
    /// cancelled it, has lost its connection: see ``SentOnce``.
    var cancelsLostRequests: Bool {
        #if canImport(FoundationNetworking)
        lock.lock(); defer { lock.unlock() }
        return ownsSession && !closed
        #else
        return false
        #endif
    }

    /// A data task, or `nil` once an SDK-owned session has been closed. With a
    /// `bodyFile`, the content of that file is the body of the request.
    func makeDataTask(
        with request: URLRequest,
        bodyFile: URL?,
        completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void
    ) -> URLSessionDataTask? {
        lock.lock(); defer { lock.unlock() }
        if closed && ownsSession { return nil }
        if let bodyFile {
            return session.uploadTask(with: request, fromFile: bodyFile, completionHandler: completionHandler)
        }
        return session.dataTask(with: request, completionHandler: completionHandler)
    }

    /// Invalidate an SDK-owned session. `cancelRunning` cancels requests that
    /// are still running; otherwise they finish first. Idempotent. A session
    /// the caller injected is left as it is.
    func close(cancelRunning: Bool) {
        lock.lock()
        let wasClosed = closed
        closed = true
        lock.unlock()
        guard !wasClosed, ownsSession else { return }
        if cancelRunning {
            session.invalidateAndCancel()
        } else {
            session.finishTasksAndInvalidate()
        }
    }

    deinit {
        close(cancelRunning: false)
    }
}

#if canImport(FoundationNetworking)
/// Ends a request whose connection was closed before the answer came.
///
/// On Linux, if that connection was kept open from an earlier request, the HTTP
/// library behind `URLSession` repeats the request by itself. It can't send the
/// body again, so without this, the request would wait there until its time
/// limit. The server might also have processed the first one already.
private final class SentOnce: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        // On another queue: `cancel()` waits for the one that this is called on.
        let request = Request(task: task)
        DispatchQueue.global().async { request.task.cancel() }
        completionHandler(nil)
    }

    /// A task can be cancelled from every thread.
    private struct Request: @unchecked Sendable {
        let task: URLSessionTask
    }
}
#endif

/// Thrown for a request on a client whose session was closed.
struct ClientClosedError: LocalizedError {
    var errorDescription: String? {
        "This client was closed; create a new one to send more requests."
    }
}

/// Run one `URLSessionDataTask` and wait for it. Cancelling the calling Swift
/// task cancels the data task and throws `CancellationError`.
///
/// Linux Foundation through Swift 5.10 lacks the throwing async
/// `URLSession.data(for:)`, so the completion-handler API is bridged here.
func performDataTask(session: ManagedSession, request: URLRequest, bodyFile: URL? = nil) async throws -> (Data, URLResponse) {
    try Task.checkCancellation()
    let handle = DataTaskHandle()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
            let made = session.makeDataTask(with: request, bodyFile: bodyFile) { data, response, error in
                if let error {
                    guard (error as? URLError)?.code == .cancelled else {
                        return continuation.resume(throwing: error)
                    }
                    if handle.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if session.cancelsLostRequests {
                        continuation.resume(throwing: URLError(.networkConnectionLost, userInfo: [
                            NSLocalizedDescriptionKey: "The connection was closed before the answer came.",
                        ]))
                    } else {
                        continuation.resume(throwing: error)
                    }
                    return
                }
                guard let data, let response else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                    return
                }
                continuation.resume(returning: (data, response))
            }
            guard let task = made else {
                continuation.resume(throwing: ClientClosedError())
                return
            }
            handle.start(task)
        }
    } onCancel: {
        handle.cancel()
    }
}

/// Connects a Swift task's cancellation to the `URLSessionDataTask` it waits on.
private final class DataTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Resume `task`, or cancel it at once when cancellation arrived first.
    func start(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        let alreadyCancelled = cancelled
        lock.unlock()
        task.resume()
        if alreadyCancelled {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

// MARK: - Body building

func makeMultipartBody(fields: [String: String], filePart: FilePart?, boundary: String) -> Data {
    var data = Data()
    let crlf = "\r\n"
    for (key, value) in fields {
        data.append("--\(boundary)\(crlf)".data(using: .utf8)!)
        data.append("Content-Disposition: form-data; name=\"\(key)\"\(crlf)\(crlf)".data(using: .utf8)!)
        data.append(value.data(using: .utf8)!)
        data.append(crlf.data(using: .utf8)!)
    }
    if let filePart {
        data.append("--\(boundary)\(crlf)".data(using: .utf8)!)
        let disposition = "Content-Disposition: form-data; name=\"file\"; filename=\"\(headerFileName(filePart.name))\"\(crlf)"
        data.append(disposition.data(using: .utf8)!)
        data.append("Content-Type: \(filePart.mime)\(crlf)\(crlf)".data(using: .utf8)!)
        data.append(filePart.data)
    }
    data.append(filePart == nil ? multipartEnd(boundary: boundary).dropFirst(2) : multipartEnd(boundary: boundary))
    return data
}

/// What follows the last part of a multipart body, with the line break that ends the part.
func multipartEnd(boundary: String) -> Data {
    return Data("\r\n--\(boundary)--\r\n".utf8)
}

/// Writes the body of an upload to a file in a new temporary folder, on a queue
/// of its own, so that a large file doesn't keep Swift's threads busy. The body
/// has the token in it, so other users of the computer can't open the folder.
func writeUpload(start: Data, file: URL, end: Data) async throws -> URL {
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("audd-upload-\(UUID().uuidString)")
            let target = folder.appendingPathComponent("body")
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
                try Data(start).write(to: target)
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                try output.seekToEnd()
                let input = try FileHandle(forReadingFrom: file)
                defer { try? input.close() }
                while try copyPart(from: input, to: output) {}
                try output.write(contentsOf: end)
                continuation.resume(returning: target)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Copies the next part of `input`. Returns `false` at its end.
private func copyPart(from input: FileHandle, to output: FileHandle) throws -> Bool {
    func copy() throws -> Bool {
        guard let part = try input.read(upToCount: 1_000_000), !part.isEmpty else { return false }
        try output.write(contentsOf: part)
        return true
    }
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: copy) // or the parts stay in memory until the end
    #else
    return try copy()
    #endif
}

/// `name` as it stands between the quotation marks of a multipart header. A
/// quotation mark or a line break in it is percent-encoded, as browsers do it:
/// written as it is, it would end the file name or the header.
func headerFileName(_ name: String) -> String {
    var encoded = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        switch scalar {
        case "\"": encoded.append(contentsOf: "%22".unicodeScalars)
        case "\r": encoded.append(contentsOf: "%0D".unicodeScalars)
        case "\n": encoded.append(contentsOf: "%0A".unicodeScalars)
        default: encoded.append(scalar)
        }
    }
    return String(encoded)
}

/// `application/x-www-form-urlencoded` body. Every byte outside the RFC 3986
/// unreserved set is percent-encoded, so `+`, `&` and `=` inside a value (a
/// signed callback URL, say) reach the server unchanged.
func urlEncodedBody(fields: [String: String]) -> String {
    return fields
        .sorted { $0.key < $1.key }
        .map { "\(formURLEncode($0.key))=\(formURLEncode($0.value))" }
        .joined(separator: "&")
}

func formURLEncode(_ value: String) -> String {
    var encoded = ""
    for byte in value.utf8 {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            encoded.unicodeScalars.append(Unicode.Scalar(byte))
        default:
            encoded += String(format: "%%%02X", byte)
        }
    }
    return encoded
}
