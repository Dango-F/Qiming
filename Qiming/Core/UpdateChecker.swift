import Foundation

@MainActor final class UpdateChecker {
    enum State: Equatable {
        case idle, checking, current, available, failed
    }

    private static let feed = URL(string: "https://api.github.com/repos/Dango-F/Qiming/releases/latest")!
    private static let releases = URL(string: "https://github.com/Dango-F/Qiming/releases/tag")!
    private static let interval: TimeInterval = 24 * 60 * 60
    private static let retryDelay: TimeInterval = 60 * 60
    private let defaults: UserDefaults
    private let session: URLSession
    private let installedVersion: String
    private var automaticChecksStarted = false
    private var scheduledCheck: Task<Void, Never>?
    var onChange: (() -> Void)?
    var onAutomaticUpdateFound: ((String) -> Void)?

    private(set) var state: State = .idle
    private var availableTag: String?
    var availableVersion: String? { availableTag.map(Self.displayVersion) }
    var releaseURL: URL? { availableTag.map { Self.releases.appendingPathComponent($0) } }

    var automaticallyChecks: Bool {
        get { defaults.object(forKey: "updates.automatic") as? Bool ?? true }
        set {
            guard newValue != automaticallyChecks else { return }
            defaults.set(newValue, forKey: "updates.automatic")
            scheduleCheck()
        }
    }

    init(defaults: UserDefaults = .standard, session: URLSession = .shared,
         installedVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") {
        self.defaults = defaults
        self.session = session
        self.installedVersion = installedVersion
        if let cached = defaults.string(forKey: "updates.latestTag"),
           Self.isNewer(cached, than: installedVersion) {
            availableTag = cached
            state = .available
        } else if defaults.object(forKey: "updates.lastSuccess") != nil {
            state = .current
        }
    }

    func startAutomaticChecks() {
        automaticChecksStarted = true
        scheduleCheck()
    }

    func checkNow() async {
        await check(automatic: false)
    }

    private func scheduleCheck(retry: Bool = false) {
        scheduledCheck?.cancel()
        scheduledCheck = nil
        guard automaticChecksStarted, automaticallyChecks, state != .checking else { return }
        let last = defaults.object(forKey: "updates.lastSuccess") as? Date
        let elapsed = last.map { max(0, Date().timeIntervalSince($0)) } ?? Self.interval
        let delay = retry ? Self.retryDelay : max(0, Self.interval - elapsed)
        scheduledCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard let self, self.automaticallyChecks, !Task.isCancelled else { return }
            self.scheduledCheck = nil
            await self.check(automatic: true)
        }
    }

    private func check(automatic: Bool) async {
        guard state != .checking else { return }
        scheduledCheck?.cancel()
        scheduledCheck = nil
        state = .checking
        onChange?()
        do {
            var request = URLRequest(url: Self.feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard !release.draft, !release.prerelease,
                  let remote = Self.versionParts(release.tagName),
                  let installed = Self.versionParts(installedVersion) else { throw URLError(.cannotParseResponse) }
            let newer = installed.lexicographicallyPrecedes(remote)
            // Only offer versions with a published installer for this build's architecture.
            let hasInstaller = release.hasInstaller(version: Self.displayVersion(release.tagName))
            guard !newer || hasInstaller else {
                throw URLError(.resourceUnavailable)
            }

            availableTag = newer ? release.tagName : nil
            defaults.set(Date(), forKey: "updates.lastSuccess")
            defaults.set(hasInstaller ? release.tagName : nil, forKey: "updates.latestTag")
            state = newer ? .available : .current
            if automatic, automaticallyChecks, let availableVersion,
               defaults.string(forKey: "updates.lastNotifiedVersion") != availableVersion {
                defaults.set(availableVersion, forKey: "updates.lastNotifiedVersion")
                onAutomaticUpdateFound?(availableVersion)
            }
        } catch {
            state = .failed
        }
        onChange?()
        scheduleCheck(retry: state == .failed)
    }

    private static func displayVersion(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    private static func versionParts(_ tag: String) -> [Int]? {
        let parts = displayVersion(tag).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        return numbers.count == 3 ? numbers : nil
    }

    private static func isNewer(_ remote: String, than installed: String) -> Bool {
        guard let remote = versionParts(remote), let installed = versionParts(installed) else { return false }
        return installed.lexicographicallyPrecedes(remote)
    }
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let state: String
    }

    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case draft, prerelease, assets
    }

    func hasInstaller(version: String) -> Bool {
        let stem = "Qiming-\(version)-macOS-arm64"
        return assets.contains { $0.state == "uploaded" && ($0.name == stem + ".dmg" || $0.name == stem + "-使用包.zip") }
    }
}
