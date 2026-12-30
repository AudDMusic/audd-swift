// Custom-catalog endpoints. NOT for music recognition — see `add`.
// `@preconcurrency import` for Foundation/FoundationNetworking — see AudD.swift
// for the rationale (URL/URLSession Sendable gap on Linux/Swift 5.10).
@preconcurrency import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// How long `list` and `delete` wait. The API can take a minute to answer.
private let answerTimeout: TimeInterval = 90

public struct CustomCatalog: Sendable {
    let http: HTTPClient
    let apiBase: URL
    /// Retry policy for uploads. Always the `.critical` class: a single
    /// attempt, no retry on 5xx or transport failures, so every failure
    /// reaches the caller.
    let uploadPolicy: RetryPolicy
    let readPolicy: RetryPolicy
    let mutatingPolicy: RetryPolicy

    /// **This is NOT how you submit audio for music recognition.** For
    /// recognition, use `recognize(...)` (or `recognizeEnterprise(...)` to
    /// scan beyond the first 12 seconds of a file). This method adds a song to your
    /// **private fingerprint catalog** so AudD's recognition can later identify
    /// *your own* tracks for *your account only*. Requires special access —
    /// contact api@audd.io if you need it enabled. With this access,
    /// `recognize(...)` searches your catalog instead of our music database.
    ///
    /// Calling this again with the same `audioID` replaces the song. Track
    /// `audioID` <-> song mappings on your side: ``list()`` returns the IDs
    /// that are in the catalog, and ``delete(audioID:)`` removes a song.
    ///
    /// The formats and the limits: https://docs.audd.io/upload_audio_endpoint
    ///
    /// The upload is sent once and never retried automatically: a 5xx or a
    /// transport failure is thrown to you. Check the error before sending it
    /// again (an upload to an `audioID` that already holds a song replaces it).
    public func add(audioID: Int, source: Source) async throws {
        let reopen = try prepareSource(source)
        let envelope = try await runWithRetry(policy: uploadPolicy) {
            var prepared = try reopen()
            prepared.formFields["audio_id"] = String(audioID)
            return try await self.http.postForm(url: self.endpoint("upload"), prepared: prepared)
        }
        _ = try catalogBody(envelope)
    }

    /// All the songs in your catalog, sorted by their `audioID`. A song that's
    /// still being added isn't in the list yet.
    public func list() async throws -> [CatalogSong] {
        let body = try await post("list", fields: [:], policy: readPolicy)
        let songs = body["result"] as? [Any] ?? []
        return try songs.compactMap { $0 as? [String: Any] }.map { try decode(CatalogSong.self, from: $0) }
    }

    /// Remove a song from your catalog. It isn't recognized anymore after that.
    /// If there's no song with this `audioID`, that isn't an error.
    public func delete(audioID: Int) async throws {
        _ = try await post("delete", fields: ["audio_id": String(audioID)], policy: mutatingPolicy)
    }

    private func endpoint(_ path: String) -> URL {
        return apiBase.appendingPathComponent(path).appendingPathComponent("/")
    }

    private func post(_ path: String, fields: [String: String], policy: RetryPolicy) async throws -> [String: Any] {
        return try catalogBody(try await runWithRetry(policy: policy) {
            return try await self.http.postURLEncoded(url: self.endpoint(path), fields: fields, timeout: answerTimeout)
        })
    }
}

/// The body of a successful response of a custom-catalog endpoint.
private func catalogBody(_ envelope: HTTPResponseEnvelope) throws -> [String: Any] {
    if envelope.httpStatus == AudDErrorCodes.httpTooLarge && envelope.jsonBody == nil {
        throw AudDError.api(AudDAPIErrorDetail(
            kind: .invalidAudio,
            errorCode: 0,
            message: "HTTP 413: the file is too large to upload. Pass its URL instead, and our server downloads it",
            httpStatus: envelope.httpStatus,
            requestID: envelope.requestID
        ))
    }
    if envelope.httpStatus >= AudDErrorCodes.httpClientErrorFloor && envelope.jsonBody == nil {
        throw AudDError.serverError(
            httpStatus: envelope.httpStatus,
            message: "HTTP \(envelope.httpStatus) with non-JSON response body",
            requestID: envelope.requestID,
            rawText: envelope.rawText
        )
    }
    guard let body = envelope.jsonBody else {
        throw AudDError.serializationError(message: "Unparseable response", rawText: envelope.rawText)
    }
    if let status = body["status"] as? String {
        if status == "error" {
            throw makeAPIError(from: body, httpStatus: envelope.httpStatus, requestID: envelope.requestID, customCatalogContext: true)
        }
        if status == "success" {
            return body
        }
    }
    throw AudDError.serverError(
        httpStatus: envelope.httpStatus,
        message: "Unexpected response status",
        requestID: envelope.requestID,
        rawText: envelope.rawText
    )
}
