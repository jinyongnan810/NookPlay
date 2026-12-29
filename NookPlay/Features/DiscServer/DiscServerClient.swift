//
//  DiscServerClient.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import Foundation

/// Errors thrown while querying a Mac disc companion server.
enum DiscServerClientError: LocalizedError {
    /// Server returned a non-HTTP or unexpected response status.
    case invalidStatus(Int)
    /// Server response could not be decoded as a `DiscManifest`.
    case invalidPayload

    /// Human-readable error message for UI display.
    var errorDescription: String? {
        switch self {
        case let .invalidStatus(code):
            "Disc server returned HTTP \(code)."
        case .invalidPayload:
            "Disc server returned an unreadable manifest."
        }
    }
}

/// Fetches live disc manifests from the Mac companion server's `/v1/disc` endpoint.
struct DiscServerClient: Sendable {
    /// Timeout used when querying `/v1/disc` (generous for optical drive spin-up).
    private static let requestTimeoutSeconds: TimeInterval = 15

    /// Requests and decodes the current `DiscManifest` from `endpoint`.
    func fetchManifest(from endpoint: DiscServerEndpoint) async throws -> DiscManifest {
        let manifestURL = endpoint.baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("disc")

        var request = URLRequest(url: manifestURL)
        request.timeoutInterval = Self.requestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DiscServerClientError.invalidPayload
        }

        guard (200 ... 299).contains(httpResponse.statusCode) else {
            throw DiscServerClientError.invalidStatus(httpResponse.statusCode)
        }

        do {
            return try JSONDecoder().decode(DiscManifest.self, from: data)
        } catch {
            throw DiscServerClientError.invalidPayload
        }
    }
}
