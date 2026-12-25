import CryptoKit
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Artist wordmark logos from TheAudioDB's free search endpoint, cached on
/// disk forever once found. A miss is remembered for three days so opening
/// the same artist page does not re-query a rate-limited free API.
@MainActor
final class ArtistLogoStore {
    static let shared = ArtistLogoStore()

    private struct SearchResponse: Decodable {
        struct Artist: Decodable {
            let strArtist: String?
            let strArtistAlternate: String?
            let strArtistLogo: String?
        }
        let artists: [Artist]?
    }

    private static let missLifetime: TimeInterval = 3 * 86_400

    private let directory: URL
    private var misses: [String: Date]
    private var inflight: [String: Task<URL?, Never>] = [:]

    private init() {
        directory = CodaPaths.applicationSupport
            .appendingPathComponent("ArtistLogos", isDirectory: true)
        let index = directory.appendingPathComponent("misses.json")
        misses = (try? JSONDecoder().decode([String: Date].self, from: Data(contentsOf: index))) ?? [:]
    }

    /// The cached logo file for this artist, downloading it first if needed.
    /// Nil means no wordmark is known; callers fall back to the text title.
    func logo(name: String, aliases: [String]) async -> URL? {
        let candidates = Self.candidates(name: name, aliases: aliases)
        guard let key = candidates.first.map(Self.normalized), !key.isEmpty else { return nil }
        let file = directory.appendingPathComponent(Self.fileName(for: key))
        if FileManager.default.fileExists(atPath: file.path) { return file }
        if let missedAt = misses[key], Date().timeIntervalSince(missedAt) < Self.missLifetime {
            return nil
        }
        if let task = inflight[key] { return await task.value }
        let task = Task<URL?, Never> { await self.fetch(candidates: candidates, key: key, file: file) }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    private func fetch(candidates: [String], key: String, file: URL) async -> URL? {
        var sawResponse = false
        for candidate in candidates {
            guard let logoURL = await search(candidate, matching: candidates, sawResponse: &sawResponse)
            else { continue }
            guard let data = try? await Self.download(logoURL), Self.isPNG(data) else { continue }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                misses[key] = nil
                saveMisses()
                return file
            } catch {
                return nil
            }
        }
        // Only a real answer counts as a miss; a network failure retries
        // on the next visit instead of hiding the logo for three days.
        if sawResponse {
            misses[key] = Date()
            saveMisses()
        }
        return nil
    }

    private func search(_ query: String, matching candidates: [String],
                        sawResponse: inout Bool) async -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.theaudiodb.com"
        components.path = "/api/v1/json/123/search.php"
        components.queryItems = [URLQueryItem(name: "s", value: query)]
        guard let url = components.url,
              let data = try? await Self.download(url),
              let response = try? JSONDecoder().decode(SearchResponse.self, from: data)
        else { return nil }
        sawResponse = true
        let wanted = Set(candidates.map(Self.normalized))
        for artist in response.artists ?? [] {
            // Strict name check so a same-named artist's logo never shows.
            let names = [artist.strArtist, artist.strArtistAlternate]
                .compactMap { $0 }
                .flatMap { $0.split(separator: ",").map(String.init) }
            guard names.contains(where: { wanted.contains(Self.normalized($0)) }),
                  let logo = artist.strArtistLogo, !logo.isEmpty,
                  let logoURL = URL(string: logo), logoURL.scheme == "https"
            else { continue }
            return logoURL
        }
        return nil
    }

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func saveMisses() {
        guard let data = try? JSONEncoder().encode(misses) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent("misses.json"), options: .atomic)
    }

    /// The artist's own name first, then aliases, at most three lookups.
    private static func candidates(name: String, aliases: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in [name] + aliases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normalized(trimmed)
            guard !trimmed.isEmpty, !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count == 3 { break }
        }
        return result
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    private static func fileName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".png"
    }

    private static func isPNG(_ data: Data) -> Bool {
        data.count > 8 && data.prefix(8).elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }
}

/// The artist's wordmark logo where one exists, else the plain text title.
struct ArtistWordmark: View {
    let name: String
    let aliases: [String]
    var alignment: HorizontalAlignment = .center
    var maxWidth: CGFloat = 390
    var shadowColor: Color = .clear

    @State private var logoFile: URL?

    var body: some View {
        Group {
            if let logoFile, let image = Self.image(at: logoFile) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: 128)
                    .shadow(color: shadowColor, radius: 8, x: 0, y: 2)
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(name)
                    .font(Theme.Typography.detailTitle)
                    .multilineTextAlignment(alignment == .leading ? .leading : .center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .shadow(color: shadowColor, radius: 8, x: 0, y: 2)
                    .accessibilityAddTraits(.isHeader)
                    .appMainTitle()
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .task(id: "\(name)|\(aliases.joined(separator: "|"))") {
            logoFile = await ArtistLogoStore.shared.logo(name: name, aliases: aliases)
        }
    }

    private static func image(at file: URL) -> Image? {
        #if os(iOS)
        guard let uiImage = UIImage(contentsOfFile: file.path) else { return nil }
        return Image(uiImage: uiImage)
        #elseif os(macOS)
        guard let nsImage = NSImage(contentsOf: file) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }
}
