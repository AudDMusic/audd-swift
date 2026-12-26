// What arrives at a server when a file is sent, over real connections.
import XCTest
@testable import AudD

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Darwin)
import Darwin
private let streamSocket = SOCK_STREAM
#elseif canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

/// Receives uploads without keeping large ones in memory. It answers with
/// `statuses`, one after the other, and then with 200.
private final class UploadServer: @unchecked Sendable {
    struct Upload {
        var head: String
        /// The first bytes of the body.
        var start: Data
        var received: Int

        var contentLength: Int? {
            for line in head.lowercased().components(separatedBy: "\r\n") where line.hasPrefix("content-length:") {
                return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
            }
            return nil
        }

        /// The content of the part `file`, for an upload that was kept completely.
        var file: Data? {
            guard let part = start.range(of: Data("name=\"file\"".utf8)),
                  let blank = start.range(of: Data("\r\n\r\n".utf8), in: part.upperBound..<start.endIndex),
                  let end = start.range(of: Data("\r\n--".utf8), in: blank.upperBound..<start.endIndex)
            else { return nil }
            return start.subdata(in: blank.upperBound..<end.lowerBound)
        }
    }

    let url: URL
    private let listener: Int32
    private let statuses: [Int]
    /// Seconds to wait after the first bytes of a body.
    private let pause: TimeInterval
    private let lock = NSLock()
    private var all: [Upload] = []

    var uploads: [Upload] {
        lock.lock(); defer { lock.unlock() }
        return all
    }

    init(statuses: [Int] = [], pause: TimeInterval = 0) throws {
        signal(SIGPIPE, SIG_IGN)
        self.statuses = statuses
        self.pause = pause
        let listener = socket(AF_INET, streamSocket, 0)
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
                if connection < 0 { return }
                receive(connection)
                close(connection)
            }
        }
    }

    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func receive(_ connection: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var data = Data()
        let blank = Data("\r\n\r\n".utf8)
        while data.range(of: blank) == nil {
            let n = read(connection, &buffer, buffer.count)
            if n <= 0 { return }
            data.append(contentsOf: buffer[..<n])
        }
        let end = data.range(of: blank)!.upperBound
        var upload = Upload(head: String(decoding: data[..<end], as: UTF8.self), start: Data(data[end...]), received: data.count - end)
        if upload.head.lowercased().contains("100-continue") { answer(connection, "HTTP/1.1 100 Continue\r\n\r\n") }
        let length = upload.contentLength ?? Int.max
        var waited = false
        while upload.received < length {
            let n = read(connection, &buffer, buffer.count)
            if n <= 0 { break }
            upload.received += n
            if upload.start.count < 100_000 { upload.start.append(contentsOf: buffer[..<n]) }
            if !waited { waited = true; Thread.sleep(forTimeInterval: pause) }
        }
        lock.lock()
        all.append(upload)
        let count = all.count
        lock.unlock()
        let status = count <= statuses.count ? statuses[count - 1] : 200
        let body = "{\"status\":\"success\",\"result\":[]}"
        answer(connection, "HTTP/1.1 \(status) Test\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
    }

    private func answer(_ connection: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = write(connection, bytes, bytes.count)
    }
}

final class UploadTests: XCTestCase {
    private var folder: URL!
    /// The folders of uploads that were there before the test.
    private var before: Set<String> = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("audd-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        before = Set(try uploadFolders())
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    /// Almost nothing of this file is really on the disk.
    private func largeFile(_ size: UInt64, name: String = "show.wav") throws -> URL {
        let file = folder.appendingPathComponent(name)
        try Data("RIFF".utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: size)
        try handle.close()
        return file
    }

    private func client(_ server: UploadServer) throws -> AudD {
        try AudD(apiToken: "test", backoffFactor: 0, enterpriseBase: server.url)
    }

    private func uploadFolders() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("audd-upload-") }
    }

    private func leftFiles() throws -> [String] {
        try uploadFolders().filter { !before.contains($0) }
    }

    private func temporaryFile() async throws -> URL {
        for _ in 0..<2000 {
            if let name = try leftFiles().first { return FileManager.default.temporaryDirectory.appendingPathComponent(name) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw POSIXError(.ENOENT)
    }

    #if os(Linux)
    /// The most memory of this program while `work` runs, above what it had before.
    private func moreMemory(during work: () async throws -> Void) async throws -> Int {
        final class Most: @unchecked Sendable { var value = 0; var ended = false }
        let resident: @Sendable () -> Int = {
            let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
            let line = status.components(separatedBy: "\n").first { $0.hasPrefix("VmRSS:") } ?? ""
            return (Int(line.filter(\.isNumber)) ?? 0) * 1024
        }
        let before = resident(), most = Most()
        Thread.detachNewThread {
            while !most.ended { most.value = max(most.value, resident()); usleep(5_000) }
        }
        defer { most.ended = true }
        try await work()
        return most.value - before
    }

    func testALongRecordingIsNotKeptInMemory() async throws {
        let size = 300_000_000
        let file = try largeFile(UInt64(size))
        let server = try UploadServer()
        defer { server.stop() }
        let audd = try client(server)
        let more = try await moreMemory { _ = try await audd.recognizeEnterprise(.file(file)) }
        XCTAssertLessThan(more, size / 3)
        XCTAssertGreaterThan(try XCTUnwrap(server.uploads.first).received, size)
        await audd.close()
    }

    func testWithoutRoomForATemporaryFileTheUploadStillWorks() async throws {
        let size = 30_000_000
        let file = try largeFile(UInt64(size))
        let server = try UploadServer()
        defer { server.stop() }
        let audd = try client(server)
        let before = ProcessInfo.processInfo.environment["TMPDIR"]
        setenv("TMPDIR", "/no-such-folder", 1)
        defer { if let before { setenv("TMPDIR", before, 1) } else { unsetenv("TMPDIR") } }
        _ = try await audd.recognizeEnterprise(.file(file))
        XCTAssertGreaterThan(try XCTUnwrap(server.uploads.first).received, size)
        await audd.close()
    }
    #endif

    func testEverySourceArrivesWholeWithItsLengthAlsoWhenItIsRepeated() async throws {
        let content = Data((0..<50_000).map { UInt8(97 + $0 % 26) })
        let small = folder.appendingPathComponent("clip.mp3")
        try content.write(to: small)
        let sources: [(String, Source)] = [
            ("clip.mp3", .file(small)),
            ("upload.bin", .data(content)),
            ("a.mp3", .stream(InputStream(data: content), name: "a.mp3")),
        ]
        for (name, source) in sources {
            let server = try UploadServer(statuses: [503, 502])
            defer { server.stop() }
            let audd = try client(server)
            _ = try await audd.recognizeEnterprise(source)
            XCTAssertEqual(server.uploads.count, 3)
            for upload in server.uploads {
                XCTAssertEqual(upload.file, content)
                XCTAssertEqual(upload.contentLength, upload.received)
                XCTAssertTrue(String(decoding: upload.start, as: UTF8.self).contains("filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n"))
            }
            await audd.close()
        }
    }

    /// Larger than what the SDK keeps in memory: the whole body has to be the same as for a small file.
    func testALargeFileIsSentLikeASmallOne() async throws {
        let size = 30_000_000
        let file = try largeFile(UInt64(size), name: "my \"show\".wav")
        let server = try UploadServer(statuses: [503])
        defer { server.stop() }
        let audd = try client(server)
        _ = try await audd.recognizeEnterprise(.file(file), limit: 3)
        let uploads = server.uploads
        XCTAssertEqual(uploads.count, 2)
        for upload in uploads {
            XCTAssertEqual(upload.contentLength, upload.received)
            XCTAssertFalse(upload.head.lowercased().contains("transfer-encoding"))
            let start = String(decoding: upload.start, as: UTF8.self)
            XCTAssertTrue(start.contains("filename=\"my %22show%22.wav\"\r\nContent-Type: application/octet-stream\r\n\r\nRIFF"))
            XCTAssertTrue(start.contains("name=\"api_token\"\r\n\r\ntest\r\n"))
            XCTAssertTrue(start.contains("name=\"limit\"\r\n\r\n3\r\n"))
            // What's around the file: the other fields, the headers of the parts and the end.
            XCTAssertTrue((1...2000).contains(upload.received - size), "\(upload.received - size)")
        }
        XCTAssertEqual(try leftFiles(), [])
        await audd.close()
    }

    func testTheTemporaryFileIsDeletedAfterACancelledUpload() async throws {
        let file = try largeFile(300_000_000)
        let server = try UploadServer(pause: 1)
        defer { server.stop() }
        let audd = try client(server)
        let call = Task { try await audd.recognizeEnterprise(.file(file)) }
        _ = try await temporaryFile()
        try await Task.sleep(nanoseconds: 300_000_000)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try leftFiles(), [])
        await audd.close()
    }

    /// It has the token in it.
    func testOtherUsersCanNotReadTheTemporaryFile() async throws {
        let file = try largeFile(100_000_000)
        let server = try UploadServer(pause: 1)
        defer { server.stop() }
        let audd = try client(server)
        let call = Task { try await audd.recognizeEnterprise(.file(file)) }
        let about = try FileManager.default.attributesOfItem(atPath: try await temporaryFile().path)
        XCTAssertEqual(try XCTUnwrap(about[.posixPermissions] as? NSNumber).intValue & 0o077, 0)
        _ = try await call.value
        XCTAssertEqual(try leftFiles(), [])
        await audd.close()
    }

    func testTheOwnSessionHasNoCache() {
        let session = ManagedSession(urlSession: nil, timeouts: HTTPRequestTimeouts(connect: 5, resource: 5))
        XCTAssertNil(session.session.configuration.urlCache)
    }

    func testALargeFileThatIsGoneIsAnInvalidArgument() throws {
        let file = try largeFile(30_000_000)
        let reopen = try prepareSource(.file(file))
        XCTAssertNotNil(try reopen().filePart)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try reopen()) { error in
            guard case AudDError.invalidArgument = error else { return XCTFail("unexpected: \(error)") }
        }
        try Data("RIFF".utf8).write(to: file) // for tearDown
    }
}
