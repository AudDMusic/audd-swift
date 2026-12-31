# audd-swift

[![Powered by AudD](https://img.shields.io/badge/Music_Recognition-AudD_API-2a4eef)](https://audd.io)
[![CI](https://github.com/AudDMusic/audd-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/AudDMusic/audd-swift/actions/workflows/ci.yml)
[![Contract](https://github.com/AudDMusic/audd-swift/actions/workflows/contract.yml/badge.svg)](https://github.com/AudDMusic/audd-swift/actions/workflows/contract.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FAudDMusic%2Faudd-swift%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/AudDMusic/audd-swift)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FAudDMusic%2Faudd-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/AudDMusic/audd-swift)

Official Swift package for [music recognition API](https://audd.io): identify music from a short audio clip, a long audio file, or a live stream.

The API itself is so simple that it can easily be used even without an SDK: [docs.audd.io](https://docs.audd.io).

**Platforms:** iOS 15+, macOS 12+, watchOS 8+, tvOS 15+, visionOS 1+, Linux. Swift 5.9+.

## Quickstart

In `Package.swift`, add the package to `dependencies`:

```swift
.package(url: "https://github.com/AudDMusic/audd-swift", from: "1.6.0"),
```

and its product to your target's `dependencies`:

```swift
.product(name: "AudD", package: "audd-swift"),
```

For macOS, your package also needs `platforms: [.macOS(.v12)]` or later. In Xcode, choose
**File → Add Package Dependencies…** and paste `https://github.com/AudDMusic/audd-swift`.

Get your API token at [dashboard.audd.io](https://dashboard.audd.io). The first 300 requests are free.

Recognize from a URL:

```swift
import AudD

let audd = try AudD(apiToken: "your-api-token")
if let result = try await audd.recognize("https://audd.tech/example.mp3") {
    print("\(result.artist ?? "?") — \(result.title ?? "?")")
}
```

Recognize from a local file:

```swift
import AudD
import Foundation

let audd = try AudD(apiToken: "your-api-token")
let file = URL(fileURLWithPath: "/path/to/clip.mp3")
if let result = try await audd.recognize(.file(file)) {
    print("\(result.artist ?? "?") — \(result.title ?? "?")")
}
```

`Source` accepts `.url(URL)`, `.file(URL)`, `.data(Data)`, or `.stream(InputStream, name:)`.
`recognize` returns `RecognitionResult?` — `nil` when the clip isn't recognized
(distinct from a thrown error).

For longer audio files (full-length songs, short-form videos, podcasts, broadcasts, DJ sets), use
`recognizeEnterprise(_:limit:...)` — it scans the whole file and returns
`[EnterpriseMatch]`, one per song detected. Every 12 seconds of audio it scans
counts as a request, so pass a small `limit:` (the most 12-second chunks to
scan) while you try it out.

## Authentication

Pass the token as a literal string:

```swift
let audd = try AudD(apiToken: "your-token")
```

Or omit it (or pass `nil` / `""`) to read `AUDD_API_TOKEN` from the
environment. `AudD.fromEnvironment()` is a convenience factory for that path:

```swift
let audd = try AudD.fromEnvironment()
```

For long-running services that rotate tokens (e.g., from a secret manager),
call `await audd.setApiToken(newToken)`. In-flight requests finish on the
previous token; subsequent requests use the new one.

## What you get back

By default `recognize` returns the core tags plus AudD's universal song link — no metadata-block opt-in needed:

```swift
import AudD

let audd = try AudD(apiToken: "your-api-token")
if let result = try await audd.recognize("https://audd.tech/example.mp3") {
    // Core tags
    print(result.artist ?? "", "—", result.title ?? "")
    print(result.album ?? "", result.releaseDate ?? "", result.label ?? "")

    // AudD's universal song page — links into every provider
    print(result.songLink ?? "")

    // Helpers — driven off songLink, work without any `returnMetadata` opt-in
    print(result.thumbnailURL ?? "")            // cover-art URL, or nil
    print(result.streamingUrl(.spotify) ?? "")  // direct or lis.tn redirect, or nil
    print(result.streamingUrls())               // [.spotify: "...", .deezer: "...", ...]
} else {
    print("no match")
}
```

If you need provider-specific metadata blocks, opt in per call. Request only what you need — each provider you ask for adds latency:

```swift
guard let result = try await audd.recognize(
    "https://audd.tech/example.mp3",
    returnMetadata: ["apple_music", "spotify"]
) else { return }

print(result.appleMusic?.url ?? "")  // direct Apple Music link
print(result.spotify?.uri ?? "")     // spotify:track:...
print(result.previewUrl() ?? "")     // first preview across requested providers, nil if none
```

Valid `returnMetadata` values: `apple_music`, `spotify`, `deezer`,
`musicbrainz`. The corresponding properties (`appleMusic`, `spotify`, …) are
`nil` when not requested.

`EnterpriseMatch` (returned by `recognizeEnterprise`) carries the same core
tags plus `score`, `isrc`, `upc`, `audioID` (set on matches from your custom
catalog, where `isCustomMatch` is `true`), and `startSeconds` / `endSeconds` —
where the song plays in your file, in seconds. These are precise because
`recognizeEnterprise` requests accurate offsets by default (pass
`accurateOffsets: false` to opt out). If the response doesn't say where the song
ends, `endSeconds` is `nil`. The raw fragment-relative `startOffset` /
`endOffset` (milliseconds within the matched fragment) sit behind them. Access
to `isrc`, `upc`, and `score` requires a Startup plan or higher — [contact
us](mailto:api@audd.io) for enterprise features.

## Reading additional metadata

The typed models cover what AudD's typed surface covers. To read additional
fields the server returns, go through `extras` (per-model) or `rawResponse`
(full payload):

```swift
// Top-level extras — anything outside the typed surface
let genre = result.extras["genre"]?.value as? String

// Nested extras inside a typed metadata block
let artwork = result.appleMusic?.extras["artwork"]?.value

// Or the full untyped payload
let raw = result.rawResponse.value
```

This is the supported API for fields outside the typed surface, such as
per-account custom fields.

For sending arbitrary form fields the typed parameters don't cover, pass an
`extraParameters` map:

```swift
let result = try await audd.recognize(
    .file(URL(fileURLWithPath: "/tmp/snippet.wav")),
    returnMetadata: ["apple_music"],
    extraParameters: ["my_custom_flag": "1"]
)
```

Typed parameters win on collision.

## Errors

Every server-side error becomes a typed `AudDError` case. Pattern-match on the
case (and on `detail.kind` for API errors) to handle whole families:

```swift
import AudD

do {
    let audd = try AudD(apiToken: "your-api-token")
    _ = try await audd.recognize("https://audd.tech/example.mp3")
} catch let AudDError.api(detail) where detail.kind == .authentication {
    // 900 / 901 / 903
    print("check your token: [#\(detail.errorCode)] \(detail.message)")
} catch let AudDError.api(detail) where detail.kind == .invalidAudio {
    // 300 / 400 / 500
    print("audio rejected: \(detail.message)")
} catch let AudDError.api(detail) {
    // Catch-all for anything the server reported
    print("AudD #\(detail.errorCode): \(detail.message) (request_id=\(detail.requestID ?? "-"))")
} catch AudDError.connection(let message, _) {
    // network / TLS / timeout — no HTTP response received
    print("connection: \(message)")
} catch AudDError.serverError(let status, let message, _, _) {
    // non-2xx with non-JSON body (gateway HTML, timeout text, etc.)
    print("server error HTTP \(status): \(message)")
} catch AudDError.serializationError(let message, _) {
    // 2xx with malformed JSON
    print("decode: \(message)")
} catch {
    // no token, a file that doesn't exist, or a cancelled task
    print(error.localizedDescription)
}
```

The `AudDErrorKind` enum maps the AudD numeric error catalog to families:
`.authentication`, `.quota`, `.subscription`, `.customCatalogAccess`,
`.invalidRequest`, `.invalidAudio`, `.rateLimit`, `.streamLimit`,
`.notReleased`, `.blocked`, `.needsUpdate`, `.server`. Every
`AudDAPIErrorDetail` carries `errorCode`, `message`, `httpStatus`,
`requestID`, `requestedParams`, `requestMethod`, `brandedMessage`, and
`rawResponse` — enough to log a full incident or open a support ticket.

## Configuration

```swift
import AudD
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // URLSession on Linux
#endif

let session = URLSession(configuration: .ephemeral)

let audd = try AudD(
    apiToken: "your-token",
    maxRetries: 3,                       // attempts per call, the first one included
    backoffFactor: 0.5,                  // initial backoff seconds (jittered)
    urlSession: session,                 // inject your own URLSession
    enterpriseURLSession: session,       // separate session for the enterprise endpoint (optional)
    onEvent: { event in                  // tracing / metrics hook
        print(event.kind, event.method, event.requestId ?? "-")
    }
)
```

**Custom URLSession.** Inject your own `URLSession` to add a custom
configuration, proxy, certificate pinning, or shared connection pool. The SDK
adds its `User-Agent` header. The enterprise endpoint can optionally use a
separate session — useful when you want a longer resource timeout for
multi-hour file processing without affecting your standard-endpoint timeouts.
If you set a session's `timeoutIntervalForResource`, leave at least 150 seconds
for [airplay reports](#past-plays-and-airplay-reports), and 300 for uploads to the
[custom catalog](#custom-catalog-advanced).

**Retries.** Calls are classified by cost and retried accordingly:

| Class | Endpoints | Retried on |
|---|---|---|
| Recognition | `recognize`, `recognizeEnterprise`, `advanced.*` | failures to connect (DNS, connect, TLS, no network) and 5xx responses |
| Read | `streams.list`, `streams.getCallbackURL`, past plays, airplay reports, `customCatalog.list`, longpoll | any network error, plus 408, 429, and 5xx |
| Mutating | `streams.setCallbackURL`, `streams.add`, `streams.delete`, `customCatalog.delete` | failures to connect only — never 5xx (the change may already have been applied) |
| Critical | `customCatalog.add` | never retried automatically: check the error before sending it again (an upload to an `audioID` that already holds a song replaces it) |

A recognition that times out, or whose connection breaks after the audio was
sent, isn't sent again, because the server may already have it. A 5xx response
arrives after the upload, so each retry sends the audio again. `maxRetries`
counts every attempt, the first one included: with `0` or `1`, every call is
sent once. Cancelling the task that awaits a call cancels its request and throws
`CancellationError`.

**Inspection.** Pass `onEvent:` to receive an `AudDEvent` for every
`recognize` and `recognizeEnterprise` request / response / exception — useful
for metrics, tracing, or dropping a `requestID` into your logs. Events never
carry the api_token or request bytes; exceptions raised from the hook are
swallowed so observability can't break the request path.

**Concurrency.** The client is an `actor` — share one instance across tasks
and structured-concurrency contexts; every method is `async` and serializes
through the actor. Token rotation via `setApiToken(_:)` takes effect on the
next outbound request; in-flight requests finish on the previous token. All
public model types and namespaces are `Sendable`.

**Lifecycle.** Call `await audd.close()` to release the underlying
`URLSession`s eagerly. `deinit` also closes; explicit close is only needed
when you want determinism (CLI tools, tests).

## Streams

Real-time recognition off radio streams, broadcast feeds, and any other
long-running URL. Configure once, then receive callbacks on your server, poll for
events, or [read the plays later](#past-plays-and-airplay-reports).

```swift
try await audd.streams.setCallbackURL("https://your.server/audd-callback")
try await audd.streams.add(url: "https://your.stream.url/listen.m3u8", radioID: 42)

for stream in try await audd.streams.list() {
    print(stream.radioID ?? 0, stream.url ?? "?", stream.streamRunning == true ? "running" : "not running")
}
```

The callback POSTs raw bytes; parse them into a typed match or notification:

```swift
// In your webhook handler, given the raw POST body as `Data`:
do {
    switch try Streams.parseCallback(bodyData) {
    case .match(let match):
        print("\(match.song?.artist ?? "?") — \(match.song?.title ?? "?")")
    case .notification(let n):
        print("notification:", n.notificationMessage ?? "?")
    }
} catch {
    print("not a callback: \(error)")
}
// answer 200 OK in every case
```

Answer `200 OK` to every POST on the callback path, and log a body you can't
read: a callback that gets another status is [put in a queue and sent
again](https://docs.audd.io/streams#using-callbacks).

A match is one play of a song. `match.song` is the top match;
`match.alternatives` can have other candidates for the same play, sometimes
with a different artist or title.

`Streams.parseCallback(_:)` is a pure function: a server that only receives
callbacks needs no client and no API token. Use it inside whichever HTTP
framework receives your AudD callbacks (Vapor, Hummingbird, queue replay tool,
etc.).

#### Per-framework wiring

**Vapor**:

```swift
import AudD
import Vapor

func routes(_ app: Application) throws {
    // By default, Vapor refuses a body over 16 KB. A callback with metadata can be larger.
    app.on(.POST, "audd-callback", body: .collect(maxSize: "1mb")) { req async -> HTTPStatus in
        do {
            let body = Data(buffer: req.body.data ?? ByteBuffer())
            switch try Streams.parseCallback(body) {
            case .match(let match):
                req.logger.info("\(match.song?.artist ?? "?") — \(match.song?.title ?? "?")")
            case .notification(let n):
                req.logger.info("notification: \(n.notificationMessage ?? "?")")
            }
        } catch {
            req.logger.warning("not a callback: \(error)")
        }
        // 200 OK in every case: a callback that gets another status is queued and sent again
        return .ok
    }
}
```

**Hummingbird**:

```swift
import AudD
import Foundation
import Hummingbird

let router = Router()

router.post("/audd-callback") { request, context -> HTTPResponse.Status in
    do {
        let body = try await request.body.collect(upTo: 1 << 20)
        switch try Streams.parseCallback(Data(buffer: body)) {
        case .match(let match):
            context.logger.info("\(match.song?.artist ?? "?") — \(match.song?.title ?? "?")")
        case .notification(let n):
            context.logger.info("notification: \(n.notificationMessage ?? "?")")
        }
    } catch {
        context.logger.warning("not a callback: \(error)")
    }
    // 200 OK in every case: a callback that gets another status is queued and sent again
    return .ok
}

let app = Application(router: router, configuration: .init(address: .hostname("0.0.0.0", port: 8080)))
try await app.runService()
```

### Longpoll

If you can't expose a public callback URL, longpoll instead. AudD still
requires a callback URL to be configured for the account
(`https://audd.tech/empty/` works as a no-op receiver), and the SDK
preflights this for you — pass `LongpollOptions(skipCallbackCheck: true)` to
skip if you've already verified.

`longpoll(...)` returns a `LongpollPoll` with three typed `AsyncStream`s —
matches, notifications, and a single-shot errors stream. Read `errors`
alongside the streams you care about, so a subscription that stops doesn't go
unnoticed:

```swift
let radioID = 1 // any integer you choose — your handle for this stream

let poll = try await audd.streams.longpoll(radioID: radioID)
defer { Task { await poll.close() } }

await withTaskGroup(of: Void.self) { group in
    group.addTask {
        for await match in poll.matches {
            print("\(match.song?.artist ?? "?") — \(match.song?.title ?? "?")")
        }
    }
    group.addTask {
        for await error in poll.errors {
            print("longpoll stopped: \(error.localizedDescription)")
        }
    }
}
```

Each request waits up to `LongpollOptions(timeout:)` seconds (1 to 120,
default 50) for new events, and the next one resumes after the newest event it
received. Matches and notifications arrive in order; a response with nothing
new is followed by a pause of 1 second, doubling up to 30. The subscription
ends with one error on `poll.errors`, and all three streams close, when the
server rejects the request (`AudDError.api` with kind `.invalidRequest`, for
example a `timeout` outside 1 to 120), on an HTTP 4xx, or when network
failures and HTTP 5xx responses outlast the retries. `await poll.close()`
stops it and cancels the request the server is holding.

`deriveLongpollCategory` is a local computation: `MD5(MD5(apiToken) + radioID)[..9]`.
The category alone is sufficient to subscribe — the api_token is never sent
over the wire for longpolls.

#### Tokenless consumers

For browser widgets, embedded extensions, or any context where shipping the
api_token would leak it: derive the category server-side, ship only the
category to the consumer, and have the consumer use `LongpollConsumer`:

```swift
import AudD

// `category` was derived on your server and shared with this process.
let consumer = LongpollConsumer(category: "abc123def")
defer { consumer.close() }

let poll = consumer.iterate()
defer { Task { await poll.close() } }

await withTaskGroup(of: Void.self) { group in
    group.addTask {
        for await match in poll.matches {
            print("\(match.song?.artist ?? "?") — \(match.song?.title ?? "?")")
        }
    }
    group.addTask {
        for await error in poll.errors {
            print("longpoll stopped: \(error.localizedDescription)")
        }
    }
}
```

`LongpollConsumer` carries no api_token. The category alone authorizes the
subscription. The returned `LongpollPoll` exposes the same
`matches` / `notifications` / `errors` streams as the authenticated path.

### Past plays and airplay reports

AudD stores the plays of your streams for 13 months, so you can also read
them later, without a server of your own. `streams.plays(...)` goes through
all the plays in a time range:

```swift
import Foundation

let start = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!
let end = ISO8601DateFormatter().date(from: "2026-12-27T00:00:00Z")!

for try await play in try audd.streams.plays(radioIDs: [42], from: start, to: end) {
    print(play.timestamp ?? "", play.song.artist ?? "", "—", play.song.title ?? "")
}
```

A play has everything that a match from a callback has, and also a `playID`
and a `startTime`. Code that takes a callback's match works with
`play.match`. Leave out the `radioIDs` to get the plays of all your streams.
Without times, you get the last 24 hours. `playsPage(...)` returns a single
page with a `nextCursor`, for example for a web page with a "Next" button.

`streams.report(...)` counts the plays of each song:

```swift
for row in try await audd.streams.report(from: start, to: end, groupBy: "song") {
    print(row.plays, row.artist, "—", row.title)
}
```

Without `groupBy`, there's a row for each stream, song and day. The days are
in UTC, or in the time zone that you set as `timezone`, for example
`Europe/Berlin`. If you set one, let the report begin and end at midnight
there, too: otherwise, the first and the last day aren't complete.

`streams.reportFile(...)` gets the report as a CSV or Excel file:

```swift
let file = try await audd.streams.reportFile(from: start, to: end, format: "xlsx")
try file.content.write(to: URL(fileURLWithPath: file.filename))
```

A report can cover up to 93 days, and `plays(...)` any number of days. The
first stored plays are from December 19, 2026, and plays are stored only
while your account has a callback URL (`https://audd.tech/empty/` is
enough). The
[docs](https://docs.audd.io/streams#past-plays-and-airplay-reports) have all
the fields.

## Documentation

Full DocC reference ships with the SDK at
[`Sources/AudD/AudD.docc/`](./Sources/AudD/AudD.docc/) — articles for
recognition, streams, errors, and streaming-helper resolution rules, plus
symbol-level docs for every public type. Build it locally:

```bash
swift package generate-documentation --target AudD
```

## Custom catalog (advanced)

> **The custom-catalog endpoint is NOT how you submit audio for music recognition.**
> For recognition, use `recognize` (or `recognizeEnterprise` to scan beyond the
> first 12 seconds of a file). The custom-catalog endpoint adds songs to your *private*
> fingerprint database.
> Requires special access — contact api@audd.io. With this access, `recognize`
> searches your songs instead of our music database.

```swift
try await audd.customCatalog.add(audioID: 42, source: .url(URL(string: "https://my.song.mp3")!))

for song in try await audd.customCatalog.list() {
    print(song.audioID ?? 0, song.durationMs ?? 0)
}

try await audd.customCatalog.delete(audioID: 42)
```

The formats and the limits are in the [documentation](https://docs.audd.io/upload_audio_endpoint).

## License

MIT — see [LICENSE](./LICENSE).

## Support

- Documentation: <https://docs.audd.io>
- Tokens: <https://dashboard.audd.io>
- Issues: <https://github.com/AudDMusic/audd-swift/issues>
- Email: api@audd.io

Runnable end-to-end examples live under [`Examples/`](./Examples/) as a
sibling SwiftPM package — kept separate from the SDK proper so consumers
don't pull in CLI executables they'll never use:

```sh
cd Examples
swift run RecognizeUrl
```
