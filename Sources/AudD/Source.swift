// Source enum + the per-attempt re-opener.
//
// URLSession does NOT auto-rewind file handles between requests, so the
// re-opener returns a fresh request body on every retry attempt.
//
// Public API: `Source` is what callers pass; internally we transform it into a
// closure of type `() throws -> RequestBody` that's invoked once per attempt.
//
// `@preconcurrency import Foundation` — Foundation's `URL` isn't formally
// `Sendable` on Linux/Swift 5.10, but it's a value type and safe to share.
@preconcurrency import Foundation

/// Audio source for `recognize(...)` / `recognizeEnterprise(...)` / `customCatalog.add(...)`.
public enum Source: @unchecked Sendable {
    /// An audio URL the AudD server will fetch. Goes in the `url` form field.
    /// Use `.url(URL(string: "https://...")!)`.
    case url(URL)

    /// A local file path. The SDK opens the file again on each retry attempt.
    /// A file larger than 10 MB is sent from the disk, not from the memory; for
    /// that, the SDK writes the request to a temporary file that only this user
    /// can read, and deletes it afterwards.
    case file(URL)

    /// Raw bytes. The buffer is reused across retries.
    case data(Data)

    /// An `InputStream`. The SDK reads it ONCE into memory; retries use the
    /// buffered bytes.
    case stream(InputStream, name: String? = nil)
}

/// Internal request body shape. Either the source goes in `url=` (no multipart)
/// or in a `file=` part (multipart).
struct PreparedRequest: Sendable {
    /// Form fields (e.g. `url`, `audio_id`, `return`). The `api_token` is added
    /// by the HTTP layer — never set it here.
    var formFields: [String: String]
    /// File part: (name, mime, bytes). Nil when the source is a URL.
    var filePart: FilePart?
}

struct FilePart: Sendable {
    var name: String
    var mime: String
    var data: Data
    /// A large file, which is sent from the disk. `data` is empty then.
    var largeFile: URL?
}

/// A larger file is sent from the disk.
let mostBytesInMemory = 10_000_000

/// Returns a re-opener closure. Calling it produces a fresh `PreparedRequest`
/// per retry attempt.
///
/// - For `.url`: each call returns a tiny `PreparedRequest` with `url=...` only.
/// - For `.file`: each call reads the file fresh, except for a large one: the
///   HTTP layer reads that one while it writes the request to the disk.
/// - For `.data`: each call references the same buffer.
/// - For `.stream`: the stream is drained once into memory on first call,
///   then reused. (Cannot rewind an `InputStream` portably.)
///
/// The returned closure is `@Sendable` so retry/scheduling layers can pass it
/// across actor boundaries. The `.stream` variant is gated by an internal
/// reference-typed buffer; access is single-threaded by construction (one
/// re-opener invocation per attempt, run sequentially by the retry loop).
func prepareSource(_ source: Source) throws -> @Sendable () throws -> PreparedRequest {
    switch source {
    case .url(let url):
        let str = url.absoluteString
        return {
            PreparedRequest(
                formFields: ["url": str],
                filePart: nil
            )
        }

    case .file(let fileURL):
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            throw AudDError.invalidArgument(
                "File does not exist at path \(fileURL.path); pass a URL, a file URL, or Data."
            )
        }
        let name = fileURL.lastPathComponent
        return {
            let isLarge = largeFileIsReadable(fileURL)
            return PreparedRequest(
                formFields: [:],
                filePart: FilePart(
                    name: name.isEmpty ? "upload.bin" : name,
                    mime: "application/octet-stream",
                    data: isLarge ? Data() : try readFile(fileURL),
                    largeFile: isLarge ? fileURL : nil
                )
            )
        }

    case .data(let data):
        return {
            PreparedRequest(
                formFields: [:],
                filePart: FilePart(
                    name: "upload.bin",
                    mime: "application/octet-stream",
                    data: data
                )
            )
        }

    case .stream(let inputStream, let name):
        // Drain once. Subsequent calls reuse the same buffer.
        // We use a class wrapper so the closure can mutate the cache.
        let cache = StreamBuffer(stream: inputStream, name: name ?? "upload.bin")
        return {
            try cache.dataForAttempt()
        }
    }
}

/// Reads a whole file into memory.
func readFile(_ file: URL) throws -> Data {
    do {
        return try Data(contentsOf: file)
    } catch {
        throw AudDError.invalidArgument("Could not read file at \(file.path): \(error.localizedDescription)")
    }
}

/// Whether `file` is a regular file that's larger than what's kept in memory.
private func largeFileIsReadable(_ file: URL) -> Bool {
    guard let about = try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path),
          about[.type] as? FileAttributeType == .typeRegular,
          let size = about[.size] as? NSNumber
    else { return false }
    return size.int64Value > Int64(mostBytesInMemory) && FileManager.default.isReadableFile(atPath: file.path)
}

/// `@unchecked Sendable`: the buffer is invoked once per retry attempt by the
/// retry loop, which executes sequentially (await between attempts). No
/// concurrent access in practice.
private final class StreamBuffer: @unchecked Sendable {
    let stream: InputStream
    let name: String
    private var cached: Data?
    private var drained: Bool = false

    init(stream: InputStream, name: String) {
        self.stream = stream
        self.name = name
    }

    func dataForAttempt() throws -> PreparedRequest {
        if let cached {
            return PreparedRequest(
                formFields: [:],
                filePart: FilePart(name: name, mime: "application/octet-stream", data: cached)
            )
        }
        if drained {
            throw AudDError.unsupportedSource(
                "Cannot retry an unseekable InputStream source. Pass Data (buffer the bytes yourself) or use a file URL or URL."
            )
        }
        drained = true
        if stream.streamStatus == .notOpen {
            stream.open()
        }
        defer {
            stream.close()
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var collected = Data()
        while stream.hasBytesAvailable {
            let read = buffer.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return stream.read(base, maxLength: buf.count)
            }
            if read < 0 {
                if let error = stream.streamError {
                    throw AudDError.connection(message: "InputStream error: \(error.localizedDescription)", underlying: error)
                }
                throw AudDError.connection(message: "InputStream read failed", underlying: nil)
            }
            if read == 0 {
                break
            }
            collected.append(buffer, count: read)
        }
        cached = collected
        return PreparedRequest(
            formFields: [:],
            filePart: FilePart(name: name, mime: "application/octet-stream", data: collected)
        )
    }
}
