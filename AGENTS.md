# AGENTS.md

This repository is the official Swift package for the AudD music recognition API (library product `AudD`; iOS 15+, macOS 12+, watchOS 8+, tvOS 15+, visionOS 1+, Linux; Swift 5.9+). It wraps the API (`https://api.audd.io/`, `https://enterprise.audd.io/`): recognition, enterprise recognition of long files, streams and longpoll, custom catalog uploads.

## Layout

- `Package.swift`: the package; `.spi.yml`: Swift Package Index documentation settings
- `Sources/AudD/AudD.swift`: the `AudD` actor (`recognize`, `recognizeEnterprise`, namespaces) and `AudDEvent`
- `Sources/AudD/Models.swift`: response models and lenient decoding (`decodeLenient`)
- `Sources/AudD/Errors.swift`: `AudDError` and `AudDErrorKind`
- `Streams.swift`, `StreamHistory.swift`, `LongpollConsumer.swift`, `CustomCatalog.swift`, `Advanced.swift`: streams, stored plays and airplay reports, longpoll, custom catalog, the `advanced` namespace
- `HTTPClient.swift`, `RetryPolicy.swift`, `Source.swift`, `Logger.swift`: transport, retry classes, sources, logging
- `Version.swift`: `AudDVersion.current`; `AudD.docc/`: the DocC catalog
- `Tests/AudDTests/`: XCTest tests; HTTP goes through `MockURLProtocol.swift`; `Fixtures/` holds their data
- `Tests/AudDTests/ContractTests.swift`: response parsing checked against fixtures from AudDMusic/audd-openapi, plus the lenient decoding cases
- `Examples/`: a separate package of command-line examples

## Commands

What CI runs (`.github/workflows/ci.yml`; Linux in the `swift:5.10` and `swift:6.0` images, and macOS 15):

```sh
swift build
swift test
swift build --package-path Examples
```

On Swift 6.0 CI also builds with complete concurrency checking, and on macOS it builds the DocC catalog:

```sh
swift build -Xswiftc -strict-concurrency=complete
swift package --allow-writing-to-directory ./.docc-build generate-documentation --target AudD --output-path ./.docc-build
```

Contract tests (`.github/workflows/contract.yml`) need a checkout of https://github.com/AudDMusic/audd-openapi:

```sh
AUDD_OPENAPI_FIXTURES=../audd-openapi/fixtures swift test --filter 'Contract'
```

## Tests and the live API

- Tests must not call the live API. Route requests through `MockURLProtocol`, as the existing tests do.
- Never put a real API token in code, tests, fixtures or docs. Use `your-api-token`.

## Conventions a change must keep

- Decoding never throws because a field is missing or has the wrong type: a convertible scalar is coerced, anything else becomes `nil` and the rest of the result survives. Use `decodeLenient` for new fields. Errors come only from `status: error` responses, undecodable JSON, transport failures and invalid caller input. The `...DoesNotThrow` and `...CoerceOrDegrade` cases in `ContractTests.swift` cover this; extend them when you add a field.
- `recognize` returns `nil` when the request succeeded and no song matched. That is not an error.
- Type names use `AudD` casing (`AudD`, `AudDError`, `AudDEvent`), never `Audd`.
- The `AudD` target enables strict concurrency checking; new types must be `Sendable`-correct and the package must keep building with `-strict-concurrency=complete` on Swift 6.
- Models keep `extras` for server fields outside the typed surface; calls take `extraParameters` for form fields the typed parameters don't cover.
- Retries follow the classes in the README's Configuration section; `customCatalog.add` is never retried automatically.
- README.md is the full reference. Update it when the public API changes.
- The version is `AudDVersion.current` in `Version.swift`. Pushing a `v*` tag runs `.github/workflows/release.yml` (build, test, docs); Swift Package Manager installs from the repository's tags. Don't tag unless asked.

## Using this SDK in another project

`Package.swift`:

```swift
.package(url: "https://github.com/AudDMusic/audd-swift", from: "1.5.22"),
```

Add `.product(name: "AudD", package: "audd-swift")` to the target's `dependencies`; for macOS, the package also needs `platforms: [.macOS(.v12)]` or later. From the README:

```swift
import AudD

let audd = try AudD(apiToken: "your-api-token")
if let result = try await audd.recognize("https://audd.tech/example.mp3") {
    print("\(result.artist ?? "?") — \(result.title ?? "?")")
}
```

- `AudD.fromEnvironment()` (or `apiToken: nil`) reads the token from `AUDD_API_TOKEN`. Get a token at https://dashboard.audd.io.
- For long files (full songs, videos, broadcasts, DJ sets) use the enterprise endpoint. It counts one request per 12 seconds of audio, so always pass `limit:` while developing:

  ```swift
  let matches = try await audd.recognizeEnterprise(
      .file(URL(fileURLWithPath: "/path/to/broadcast.mp3")),
      limit: 1
  )
  ```

- Full docs: https://docs.audd.io/sdks/swift (markdown: https://docs.audd.io/sdks/swift.md). Guide for agents adding AudD to a project: https://docs.audd.io/AGENTS.md
