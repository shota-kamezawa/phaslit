import Foundation
import PhaslitLocalization

/// Strictly parsed stable 3-part semantic version (`X.Y.Z` without prerelease or build metadata).
package struct StableSemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    package let major: Int
    package let minor: Int
    package let patch: Int

    package var description: String {
        "\(major).\(minor).\(patch)"
    }

    package var tagString: String {
        "v\(major).\(minor).\(patch)"
    }

    package init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses a strict stable release tag (`vX.Y.Z` or `X.Y.Z`).
    ///
    /// Rejects whitespace, uppercase `V`, leading zeros, non-3-part versions,
    /// prerelease suffixes (e.g. `-beta.1`, `-rc.1`), and build metadata (`+...`).
    package init?(strictStableTag rawTag: String) {
        guard !rawTag.isEmpty else {
            return nil
        }
        let body: Substring = rawTag.hasPrefix("v") ? rawTag.dropFirst() : rawTag[...]
        self.init(strictShortVersion: body)
    }

    /// Parses a strict 3-part version string without any `v` prefix (`X.Y.Z`).
    package init?(strictShortVersion rawVersion: String) {
        self.init(strictShortVersion: rawVersion[...])
    }

    private init?(strictShortVersion body: Substring) {
        guard !body.isEmpty else {
            return nil
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
            let major = Self.parseCanonicalNonNegativeInt(parts[0]),
            let minor = Self.parseCanonicalNonNegativeInt(parts[1]),
            let patch = Self.parseCanonicalNonNegativeInt(parts[2])
        else {
            return nil
        }
        self.init(major: major, minor: minor, patch: patch)
    }

    package static func < (lhs: StableSemanticVersion, rhs: StableSemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    private static func parseCanonicalNonNegativeInt(_ raw: Substring) -> Int? {
        guard !raw.isEmpty else {
            return nil
        }
        if raw.count > 1, raw.first == "0" {
            return nil
        }
        guard raw.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(raw)
    }
}

/// Parsed representation of the currently running app's `CFBundleShortVersionString`.
package struct CurrentAppVersion: Equatable, Sendable {
    package let base: StableSemanticVersion
    package let isPrerelease: Bool
    package let rawString: String

    /// Parses `X.Y.Z`, `X.Y.Z+<build>`, or `X.Y.Z-<prerelease>[+<build>]`.
    package init?(versionString: String) {
        guard !versionString.isEmpty,
            versionString.trimmingCharacters(in: .whitespacesAndNewlines) == versionString
        else {
            return nil
        }

        let withoutBuild: Substring
        if let plusIndex = versionString.firstIndex(of: "+") {
            let buildPart = versionString[versionString.index(after: plusIndex)...]
            guard !buildPart.isEmpty else {
                return nil
            }
            withoutBuild = versionString[..<plusIndex]
        } else {
            withoutBuild = versionString[...]
        }

        if let dashIndex = withoutBuild.firstIndex(of: "-") {
            let basePart = withoutBuild[..<dashIndex]
            let prereleasePart = withoutBuild[withoutBuild.index(after: dashIndex)...]
            guard !prereleasePart.isEmpty,
                let base = StableSemanticVersion(strictShortVersion: String(basePart))
            else {
                return nil
            }
            self.base = base
            self.isPrerelease = true
            self.rawString = versionString
        } else {
            guard let base = StableSemanticVersion(strictShortVersion: String(withoutBuild)) else {
                return nil
            }
            self.base = base
            self.isPrerelease = false
            self.rawString = versionString
        }
    }

    /// Returns `true` when the given stable release is strictly newer than this running version.
    ///
    /// A prerelease such as `1.0.0-beta.1` is considered older than the final `1.0.0` release.
    package func isOlderThan(stable candidate: StableSemanticVersion) -> Bool {
        if candidate != base {
            return candidate > base
        }
        return isPrerelease
    }
}

/// Verified stable release available on GitHub Releases.
package struct AvailableAppUpdate: Equatable, Sendable {
    package let version: StableSemanticVersion
    package let tagName: String
    package let releasePageURL: URL
    package let publishedAt: Date?

    package init(
        version: StableSemanticVersion,
        tagName: String,
        releasePageURL: URL,
        publishedAt: Date? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.releasePageURL = releasePageURL
        self.publishedAt = publishedAt
    }
}

/// Result of checking GitHub Releases for a newer stable version.
package enum AppUpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: StableSemanticVersion)
    case updateAvailable(AvailableAppUpdate)
}

/// UI-facing update check state tracked by `PhaslitViewModel`.
package enum AppUpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(version: StableSemanticVersion)
    case updateAvailable(AvailableAppUpdate)
    case failed(message: String)
}

/// Errors produced during manual or automatic update checks.
package enum AppUpdateCheckError: LocalizedError, Equatable, Sendable {
    case invalidCurrentVersion(String)
    case networkFailure(String)
    case unexpectedHTTPStatus(Int)
    case invalidResponse
    case noStableReleaseFound

    package var errorDescription: String? {
        switch self {
        case .invalidCurrentVersion(let version):
            return PhaslitL10n.format("error.update.invalidCurrentVersion", version)
        case .networkFailure(let detail):
            return PhaslitL10n.format("error.update.networkFailure", detail)
        case .unexpectedHTTPStatus(let statusCode):
            return PhaslitL10n.format("error.update.unexpectedHTTPStatus", statusCode)
        case .invalidResponse:
            return PhaslitL10n.string("error.update.invalidResponse")
        case .noStableReleaseFound:
            return PhaslitL10n.string("error.update.noStableReleaseFound")
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .invalidCurrentVersion:
            return PhaslitL10n.string("error.update.recovery.invalidCurrentVersion")
        case .networkFailure:
            return PhaslitL10n.string("error.update.recovery.checkConnection")
        case .unexpectedHTTPStatus, .invalidResponse, .noStableReleaseFound:
            return PhaslitL10n.string("error.update.recovery.tryAgainLater")
        }
    }
}

/// Minimal subset of the GitHub Releases REST API response needed for stable release selection.
package struct GitHubReleaseRecord: Decodable, Equatable, Sendable {
    package let tagName: String
    package let htmlURL: String
    package let draft: Bool
    package let prerelease: Bool
    package let publishedAt: String?

    package init(
        tagName: String,
        htmlURL: String,
        draft: Bool = false,
        prerelease: Bool = false,
        publishedAt: String? = nil
    ) {
        self.tagName = tagName
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.publishedAt = publishedAt
    }

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
    }
}

/// Filters GitHub release records so unstable tags and untrusted URLs are never selected or opened.
package enum StableReleaseSelector {
    package static let defaultRepository = "shota-kamezawa/phaslit"

    /// Validates that `rawURLString` points directly to the exact HTTPS release tag page on `github.com`
    /// and that `tagName` itself is a strictly stable semantic version tag.
    package static func validatedReleaseURL(
        _ rawURLString: String,
        repository: String = defaultRepository,
        tagName: String
    ) -> URL? {
        guard StableSemanticVersion(strictStableTag: tagName) != nil,
            let components = URLComponents(string: rawURLString),
            components.scheme?.lowercased() == "https",
            components.host?.lowercased() == "github.com",
            components.port == nil,
            components.user == nil,
            components.password == nil,
            components.query == nil,
            components.fragment == nil,
            components.path == "/\(repository)/releases/tag/\(tagName)"
        else {
            return nil
        }
        return components.url
    }

    /// Selects the highest-versioned stable release record with a validated GitHub release page URL.
    package static func selectLatestStableRelease(
        from releases: [GitHubReleaseRecord],
        repository: String = defaultRepository
    ) -> AvailableAppUpdate? {
        var best: AvailableAppUpdate?

        for record in releases {
            guard !record.draft,
                !record.prerelease,
                let version = StableSemanticVersion(strictStableTag: record.tagName),
                let releaseURL = validatedReleaseURL(
                    record.htmlURL,
                    repository: repository,
                    tagName: record.tagName
                )
            else {
                continue
            }

            let candidate = AvailableAppUpdate(
                version: version,
                tagName: record.tagName,
                releasePageURL: releaseURL,
                publishedAt: parsePublishedDate(record.publishedAt)
            )

            guard let currentBest = best else {
                best = candidate
                continue
            }

            if candidate.version > currentBest.version {
                best = candidate
            } else if candidate.version == currentBest.version {
                if let candidateDate = candidate.publishedAt {
                    if let bestDate = currentBest.publishedAt {
                        if candidateDate > bestDate {
                            best = candidate
                        }
                    } else {
                        best = candidate
                    }
                }
            }
        }

        return best
    }

    /// Evaluates whether the provided GitHub release records contain a stable update newer than the running app.
    package static func evaluate(
        releases: [GitHubReleaseRecord],
        currentVersionString: String,
        repository: String = defaultRepository
    ) throws -> AppUpdateCheckResult {
        guard let current = CurrentAppVersion(versionString: currentVersionString) else {
            throw AppUpdateCheckError.invalidCurrentVersion(currentVersionString)
        }
        guard let latest = selectLatestStableRelease(from: releases, repository: repository) else {
            throw AppUpdateCheckError.noStableReleaseFound
        }
        if current.isOlderThan(stable: latest.version) {
            return .updateAvailable(latest)
        }
        return .upToDate(currentVersion: current.base)
    }

    private static func parsePublishedDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else {
            return nil
        }
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: raw) {
            return date
        }
        let standardFormatter = ISO8601DateFormatter()
        standardFormatter.formatOptions = [.withInternetDateTime]
        return standardFormatter.date(from: raw)
    }
}

/// Abstraction for checking whether a newer stable release is available.
package protocol AppUpdateChecking: Sendable {
    func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult
}

/// Offline no-op checker used by default in unit tests and offscreen rendering.
package struct NoOpAppUpdateChecker: AppUpdateChecking {
    package init() {}

    package func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult {
        guard let current = CurrentAppVersion(versionString: currentVersionString) else {
            throw AppUpdateCheckError.invalidCurrentVersion(currentVersionString)
        }
        return .upToDate(currentVersion: current.base)
    }
}

/// Checks the GitHub Releases REST API using `URLSession` with zero external dependencies.
package struct GitHubReleaseUpdateChecker: AppUpdateChecking {
    package typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    package static let defaultAPIBaseURL: URL = {
        guard let url = URL(string: "https://api.github.com") else {
            preconditionFailure("Invalid constant GitHub API base URL")
        }
        return url
    }()
    package static let defaultPerPage = 30
    package static let defaultTimeoutInterval: TimeInterval = 10.0

    package let repository: String
    package let apiBaseURL: URL
    package let perPage: Int
    package let timeoutInterval: TimeInterval
    private let dataFetcher: DataFetcher

    package init(
        repository: String = StableReleaseSelector.defaultRepository,
        apiBaseURL: URL = GitHubReleaseUpdateChecker.defaultAPIBaseURL,
        perPage: Int = GitHubReleaseUpdateChecker.defaultPerPage,
        timeoutInterval: TimeInterval = GitHubReleaseUpdateChecker.defaultTimeoutInterval,
        dataFetcher: @escaping DataFetcher = { request in
            try await URLSession.shared.data(for: request)
        }
    ) {
        self.repository = repository
        self.apiBaseURL = apiBaseURL
        self.perPage = perPage
        self.timeoutInterval = timeoutInterval
        self.dataFetcher = dataFetcher
    }

    package func makeRequest(currentVersionString: String) throws -> URLRequest {
        var components = URLComponents(
            url: apiBaseURL.appending(path: "repos/\(repository)/releases"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "per_page", value: String(perPage))]
        guard let url = components?.url else {
            throw AppUpdateCheckError.invalidResponse
        }

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeoutInterval
        )
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Phaslit/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        return request
    }

    package func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult {
        guard CurrentAppVersion(versionString: currentVersionString) != nil else {
            throw AppUpdateCheckError.invalidCurrentVersion(currentVersionString)
        }

        let request = try makeRequest(currentVersionString: currentVersionString)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataFetcher(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppUpdateCheckError.networkFailure(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AppUpdateCheckError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw AppUpdateCheckError.unexpectedHTTPStatus(httpResponse.statusCode)
        }

        let records: [GitHubReleaseRecord]
        do {
            records = try JSONDecoder().decode([GitHubReleaseRecord].self, from: data)
        } catch {
            throw AppUpdateCheckError.invalidResponse
        }

        return try StableReleaseSelector.evaluate(
            releases: records,
            currentVersionString: currentVersionString,
            repository: repository
        )
    }
}
