import SwiftUI

// Manual, metadata-only check. Installation remains in the signed Sparkle channel.
enum GitHubUpdate: Equatable {
    case newer(String), current, ahead(String), missing, unrecognized, unavailable

    static let releases = URL(string:"https://github.com/chenzhh16-cyber/CytoRhytm/releases")!
    static let latest = URL(string:"https://api.github.com/repos/chenzhh16-cyber/CytoRhytm/releases/latest")!

    static func evaluate(_ data: Data, status: Int, installed: String) -> Self {
        struct Release: Decodable { let tag_name: String }
        if status == 404 { return .missing }
        guard status == 200, let release = try? JSONDecoder().decode(Release.self, from:data) else {
            return .unavailable
        }
        let tag = release.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        func parts(_ text: String) -> [Int]? {
            let fields = text.split(separator:".", omittingEmptySubsequences:false)
            guard fields.count == 3, fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } })
            else { return nil }
            let values = fields.compactMap { Int($0) }
            return values.count == 3 ? values : nil
        }
        guard let local = parts(installed), let remote = parts(version) else { return .unrecognized }
        if local == remote { return .current }
        return local.lexicographicallyPrecedes(remote) ? .newer(version) : .ahead(version)
    }

    static func check(_ installed: String) async -> Self {
        var request = URLRequest(url:latest, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField:"Accept")
        request.setValue("CytoRhytm", forHTTPHeaderField:"User-Agent")
        let session = URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for:request)
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            return evaluate(data, status:http.statusCode, installed:installed)
        } catch { return .unavailable }
    }
}

struct GitHubUpdateSheet: View {
    let m: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var result: GitHubUpdate?
    private let installed = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "–"

    private var message: String {
        switch result {
        case .newer(let v): return m.tr("Version \(v) is available on GitHub.","GitHub 上有新版本 \(v)。")
        case .current: return m.tr("This version matches the latest GitHub release.","当前版本与 GitHub 最新正式版一致。")
        case .ahead(let v): return m.tr("This build is ahead of the latest GitHub release (\(v)).","本机版本高于 GitHub 最新正式版 \(v)。")
        case .missing: return m.tr("No public release was found. The repository may be unavailable.","未找到公开正式版，仓库也可能暂时不可访问。")
        case .unrecognized: return m.tr("Couldn’t compare the version numbers.","无法比较版本号，请查看发布页。")
        case .unavailable: return m.tr("Couldn’t check GitHub. Try again later.","暂时无法检查 GitHub 更新，请稍后重试。")
        case nil: return m.tr("Checking GitHub Releases…","正在检查 GitHub 发布版本…")
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text("CytoRhytm \(installed)").sectionHeading()
            HStack {
                if result == nil { ProgressView().controlSize(.small) }
                Text(message).fixedSize(horizontal:false,vertical:true)
            }
            HStack {
                Link(m.tr("View GitHub Releases","查看 GitHub 发布页"),destination:GitHubUpdate.releases)
                Spacer()
                Button(m.tr("Close","关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width:410)
        .task { result = await GitHubUpdate.check(installed) }
    }
}
