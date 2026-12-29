// Compile with macos/Sources/GitHubUpdate.swift. Network access is opt-in.
import Foundation

@main
enum GitHubUpdateTests {
    @MainActor static func main() async {
        func evaluate(_ tag: String, status: Int = 200, draft: Bool = false,
                      prerelease: Bool = false) -> GitHubUpdate {
            let data = Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease)}"#.utf8)
            return GitHubUpdate.evaluate(data,status:status,installed:"0.3.9")
        }
        precondition(evaluate("v0.3.10") == .newer("0.3.10"))
        precondition(evaluate("0.10.0") == .newer("0.10.0"))
        precondition(evaluate("v0.3.9") == .current)
        precondition(evaluate("v0.3.8") == .ahead("0.3.8"))
        precondition(evaluate("v1.0.0",draft:true) == .unavailable)
        precondition(evaluate("v1.0.0",prerelease:true) == .unavailable)
        precondition(evaluate("v1.0.0",status:403) == .unavailable)
        for tag in ["v0.4.0-beta","v0.4","v0..4","v0.4.0.1","v+1.0.0","main"] {
            precondition(evaluate(tag) == .unavailable)
        }
        precondition(GitHubUpdate.evaluate(Data(),status:200,installed:"0.3.9") == .unavailable)

        let suite = "org.cytorhytm.updates.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let now = Date()
        var calls = 0
        var result = GitHubUpdate.newer("0.3.10")
        func makeChecker() -> GitHubUpdates {
            GitHubUpdates(defaults:defaults,installed:"0.3.9") { installed in
                precondition(installed == "0.3.9")
                calls += 1
                return result
            }
        }
        let first = makeChecker()
        precondition(first.automatic)
        first.checkIfDue(now:now)
        first.checkIfDue(now:now)
        await first.pending?.value
        precondition(first.notice == result && calls == 1)
        first.dismiss()
        precondition(first.notice == nil)
        let next = makeChecker()
        next.checkIfDue(now:now.addingTimeInterval(86399))
        precondition(next.pending == nil)
        result = .unavailable
        next.checkIfDue(now:now.addingTimeInterval(86400))
        await next.pending?.value
        precondition(calls == 2 && next.notice == nil)
        next.automatic = false
        let disabled = makeChecker()
        disabled.checkIfDue(now:now.addingTimeInterval(172800))
        precondition(!disabled.automatic && disabled.pending == nil)
        disabled.checkManually()
        await disabled.pending?.value
        precondition(calls == 3 && disabled.notice == .unavailable)
        disabled.dismiss()
        disabled.automatic = true
        precondition(disabled.pending == nil)
        result = .current
        disabled.checkIfDue(now:now.addingTimeInterval(172800))
        await disabled.pending?.value
        precondition(calls == 4 && disabled.notice == nil)
        disabled.checkIfDue(now:now.addingTimeInterval(259200))
        disabled.checkManually()
        precondition(disabled.notice == .checking)
        await disabled.pending?.value
        precondition(calls == 5 && disabled.notice == .current)
        disabled.dismiss()
        result = .newer("0.4.0")
        disabled.checkIfDue(now:now.addingTimeInterval(345600))
        let cancelled = disabled.pending
        disabled.automatic = false
        await cancelled?.value
        precondition(disabled.pending == nil && disabled.notice == nil)
        print("GitHub version comparison, scheduling, manual checks, cancellation and offline behavior passed")
        if CommandLine.arguments.contains("--live") {
            let live = await GitHubUpdate.check("0.0.0")
            guard case .newer(let version) = live else { fatalError("No public release found") }
            print("Live GitHub release",version)
        }
    }
}
