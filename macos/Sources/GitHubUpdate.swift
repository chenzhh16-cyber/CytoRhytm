import Foundation
import Combine

enum GitHubUpdate: Equatable {
    case checking, newer(String), current, ahead(String), unavailable

    static let repository = URL(string:"https://github.com/chenzhh16-cyber/CytoRhytm")!
    private static let releases = repository.absoluteString + "/releases"
    static let releasesURL = URL(string:releases + "/latest")!
    static let latest = URL(string:"https://api.github.com/repos/chenzhh16-cyber/CytoRhytm/releases/latest")!

    static func evaluate(_ data: Data, status: Int, installed: String) -> Self {
        struct Release: Decodable {
            let tag_name: String
            let draft, prerelease: Bool
        }
        guard status == 200, let release = try? JSONDecoder().decode(Release.self, from:data),
              !release.draft, !release.prerelease else { return .unavailable }
        return compare(tag:release.tag_name, installed:installed)
    }

    private static func compare(tag: String, installed: String) -> Self {
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        func parts(_ text: String) -> [Int]? {
            let fields = text.split(separator:".", omittingEmptySubsequences:false)
            guard fields.count == 3, fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } })
            else { return nil }
            let values = fields.compactMap { Int($0) }
            return values.count == 3 ? values : nil
        }
        guard let local = parts(installed), let remote = parts(version) else { return .unavailable }
        if local == remote { return .current }
        return local.lexicographicallyPrecedes(remote) ? .newer(version) : .ahead(version)
    }

    static func check(_ installed: String) async -> Self {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration:configuration)
        defer { session.invalidateAndCancel() }
        return await check(installed) { try await session.data(for:$0) }
    }

    static func check(_ installed: String, using load: (URLRequest) async throws -> (Data, URLResponse)) async -> Self {
        // GitHub redirects /latest to its current release tag without consuming REST API quota.
        var page = URLRequest(url:releasesURL, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:8)
        page.httpMethod = "HEAD"
        page.setValue("CytoRhytm", forHTTPHeaderField:"User-Agent")
        let prefix = releases + "/tag/"
        if let (_, response) = try? await load(page),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let url = response.url?.absoluteString, url.hasPrefix(prefix) {
            let result = compare(tag:String(url.dropFirst(prefix.count)), installed:installed)
            if result != .unavailable { return result }
        }

        guard !Task.isCancelled else { return .unavailable }
        var request = URLRequest(url:latest, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField:"Accept")
        request.setValue("CytoRhytm", forHTTPHeaderField:"User-Agent")
        do {
            let (data, response) = try await load(request)
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            return evaluate(data, status:http.statusCode, installed:installed)
        } catch { return .unavailable }
    }
}

@MainActor
final class GitHubUpdates: ObservableObject {
    private let defaults: UserDefaults
    private let fetch: (String) async -> GitHubUpdate
    private let enabledKey = "CytoRhytm.automaticGitHubChecks"
    private let lastKey = "CytoRhytm.lastGitHubCheck"
    private(set) var pending: Task<Void, Never>?
    let installed: String
    @Published private(set) var notice: GitHubUpdate?

    init(defaults: UserDefaults = .standard,
         installed: String = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "–",
         fetch: @escaping (String) async -> GitHubUpdate = GitHubUpdate.check) {
        self.defaults = defaults
        self.installed = installed
        self.fetch = fetch
    }

    var automatic: Bool {
        get { defaults.object(forKey:enabledKey) as? Bool ?? true }
        set {
            defaults.set(newValue,forKey:enabledKey)
            if newValue { checkIfDue() }
            else if notice != .checking {
                pending?.cancel()
                pending = nil
                notice = nil
            }
        }
    }

    func checkIfDue(now: Date = Date()) {
        guard automatic, pending == nil else { return }
        if let last = defaults.object(forKey:lastKey) as? Date,
           (0..<86400).contains(now.timeIntervalSince(last)) { return }
        start(now)
    }

    func checkManually() {
        // A click during the startup request should show its result without a second request.
        notice = .checking
        if pending == nil { start(Date()) }
    }

    func dismiss() { notice = nil }

    private func start(_ now: Date) {
        defaults.set(now,forKey:lastKey)
        pending = Task {
            guard !Task.isCancelled else { return }
            let result = await fetch(installed)
            guard !Task.isCancelled else { return }
            pending = nil
            if case .newer = result { notice = result }
            else if notice == .checking { notice = result }
            else if result != .unavailable { notice = nil }
        }
    }
}
