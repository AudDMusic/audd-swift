// A server can close a connection that was kept open from an earlier call, after
// all of the next request has arrived there. It might have processed this
// request, so a paid one isn't sent again, and the call ends with an error.
//
// Only on Linux: there, the HTTP library behind URLSession repeats such a
// request by itself. With Swift 5.10, Foundation can also miss what happens on
// the new connection. The call then waits until its time limit, so these tests
// need Swift 6.
#if os(Linux) && compiler(>=6.0)
import FoundationNetworking
import Glibc
import XCTest
@testable import AudD

/// Keeps its connections open. It answers every request except for the second
/// one: after all of it has arrived, it closes that connection.
private final class KeepAliveServer: @unchecked Sendable {
    let url: URL
    private let listener: Int32
    private let lock = NSLock()
    private var complete = 0

    /// How many requests have arrived completely.
    var requests: Int {
        lock.lock(); defer { lock.unlock() }
        return complete
    }

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        self.listener = listener
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                if connection < 0 {
                    close(listener)
                    return
                }
                Thread.detachNewThread { [self] in
                    serve(connection)
                    close(connection)
                }
            }
        }
    }

    /// Ends the thread that waits for connections. It closes the socket itself:
    /// another one could get the same number before it has noticed the end.
    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
    }

    private func serve(_ connection: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let blank = Data("\r\n\r\n".utf8)
        while true {
            var data = Data()
            while data.range(of: blank) == nil {
                let n = read(connection, &buffer, buffer.count)
                if n <= 0 { return }
                data.append(contentsOf: buffer[..<n])
            }
            let end = data.range(of: blank)!.upperBound
            let head = String(decoding: data[..<end], as: UTF8.self).lowercased()
            if head.contains("100-continue") { answer(connection, "HTTP/1.1 100 Continue\r\n\r\n") }
            let line = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
            let length = line.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            var received = data.count - end
            while received < length {
                let n = read(connection, &buffer, buffer.count)
                if n <= 0 { return }
                received += n
            }
            lock.lock()
            complete += 1
            let number = complete
            lock.unlock()
            if number == 2 { return }
            let body = "{\"status\":\"success\",\"result\":[]}"
            answer(connection, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        }
    }

    private func answer(_ connection: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = write(connection, bytes, bytes.count)
    }
}

final class ReusedConnectionTests: XCTestCase {
    private let file = Data(repeating: 1, count: 300_000)

    /// Makes the same call twice. Returns the error of the second one, which has five seconds.
    private func secondError(
        maxRetries: Int = 1, _ call: @escaping @Sendable (AudD) async throws -> Void
    ) async throws -> (error: Error?, requests: Int) {
        let server = try KeepAliveServer()
        defer { server.stop() }
        let audd = try AudD(apiToken: "test-token", maxRetries: maxRetries, backoffFactor: 0.01, apiBase: server.url, enterpriseBase: server.url)
        try await call(audd)
        let second = Task { try await call(audd) }
        let limit = Task {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            second.cancel()
        }
        defer { limit.cancel() }
        do {
            try await second.value
            return (nil, server.requests)
        } catch {
            return (error, server.requests)
        }
    }

    private func assertSentOnce(_ call: @escaping @Sendable (AudD) async throws -> Void, line: UInt = #line) async throws {
        let (error, requests) = try await secondError(maxRetries: 3, call)
        guard case .connection? = error as? AudDError else {
            return XCTFail("the second call ended with \(String(describing: error))", line: line)
        }
        XCTAssertEqual(requests, 2, line: line)
    }

    func testALongFileIsSentOnce() async throws {
        let file = self.file
        try await assertSentOnce { _ = try await $0.recognizeEnterprise(.data(file), limit: 1) }
    }

    func testAClipIsSentOnce() async throws {
        let file = self.file
        try await assertSentOnce { _ = try await $0.recognize(.data(file)) }
    }

    func testAURLIsSentOnce() async throws {
        let url = URL(string: "https://example.com/show.mp3")!
        try await assertSentOnce { _ = try await $0.recognizeEnterprise(.url(url), limit: 1) }
    }

    func testAFileOnTheDiskIsSentOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("show.mp3")
        try Data(repeating: 1, count: 12_000_000).write(to: path)
        try await assertSentOnce { _ = try await $0.recognizeEnterprise(.file(path), limit: 1) }
    }

    func testTheListOfStreamsIsAskedForAgain() async throws {
        let (error, requests) = try await secondError(maxRetries: 2) { _ = try await $0.streams.list() }
        XCTAssertNil(error)
        XCTAssertEqual(requests, 3)
    }

    func testCancellingStillThrowsACancellationError() async throws {
        let server = try KeepAliveServer()
        defer { server.stop() }
        let audd = try AudD(apiToken: "test-token", maxRetries: 1, apiBase: server.url, enterpriseBase: server.url)
        let file = self.file
        let call = Task { _ = try await audd.recognize(.data(file)) }
        call.cancel()
        do {
            try await call.value
            XCTFail("the call wasn't cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}
#endif
