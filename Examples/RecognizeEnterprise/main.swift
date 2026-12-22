// Recognize music beyond the first 12 seconds of an audio file on the
// enterprise endpoint, and print where in the file each song starts.
//
// Usage: AUDD_API_TOKEN=... swift run RecognizeEnterprise <path-to-audio-file>
//
// Get your API token at https://dashboard.audd.io.
import Foundation
import AudD

@main
struct RecognizeEnterpriseExample {
    static func main() async {
        guard CommandLine.arguments.count == 2 else {
            print("usage: swift run RecognizeEnterprise <path-to-audio-file>")
            exit(1)
        }
        let fileURL = URL(fileURLWithPath: CommandLine.arguments[1])

        do {
            // Reads AUDD_API_TOKEN. The public "test" token works on the
            // standard endpoint only.
            let audd = try AudD.fromEnvironment()
            defer {
                Task { await audd.close() }
            }
            // Each 12-second chunk scanned counts as a request: keep the
            // limit small while you try this out, and drop it to scan the
            // whole file.
            let matches = try await audd.recognizeEnterprise(
                .file(fileURL),
                limit: 1
            )
            if matches.isEmpty {
                print("No matches")
                return
            }
            for m in matches {
                // startSeconds: where the song starts in your file, in seconds
                let start = m.startSeconds.map { "\($0) s" } ?? "?"
                print("\(start)  \(m.artist ?? "?") — \(m.title ?? "?")")
                if let score = m.score { print("    Score: \(score)") }
                if let isrc = m.isrc { print("    ISRC: \(isrc)") }
                if let upc = m.upc { print("    UPC: \(upc)") }
            }
        } catch {
            print("Error: \(error)")
            exit(1)
        }
    }
}
