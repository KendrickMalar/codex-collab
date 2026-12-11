import Foundation

public struct SemVer: Sendable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int
    public let prerelease: String?

    public init(_ major: Int, _ minor: Int, _ patch: Int, prerelease: String? = nil) {
        self.major = major; self.minor = minor; self.patch = patch; self.prerelease = prerelease
    }

    public struct ParseError: Error, Sendable { public let text: String }

    /// `codex-cli 0.177.0-alpha.2.1` のような文字列から、最初の X.Y.Z を読む。接尾辞は保持するだけで比較には使わない。
    public static func parse(_ text: String) throws -> SemVer {
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let core = token.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let nums = core[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            if nums.count == 3, let a = nums[0], let b = nums[1], let c = nums[2] {
                return SemVer(a, b, c, prerelease: core.count > 1 ? String(core[1]) : nil)
            }
        }
        throw ParseError(text: text)
    }

    /// 比較は major.minor.patch だけ。接尾辞は見ない。
    public static func < (l: SemVer, r: SemVer) -> Bool {
        (l.major, l.minor, l.patch) < (r.major, r.minor, r.patch)
    }
    public static func == (l: SemVer, r: SemVer) -> Bool {
        (l.major, l.minor, l.patch) == (r.major, r.minor, r.patch) && l.prerelease == r.prerelease
    }
    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.map { "-\($0)" } ?? "")
    }
}

public let minimumCodex = SemVer(0, 171, 0)

public enum CodexHealth: Sendable {
    case ok(URL, SemVer)
    case notFound
    case tooOld(SemVer)
    case notLoggedIn
}

public struct CodexLocator: Sendable {
    /// 外部コマンドの実行。時間切れ・起動失敗は status -1。
    public typealias Runner = @Sendable (URL, [String], Duration) async -> (status: Int32, stdout: String)

    public static let chatGPTBundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"

    private let environment: [String: String]
    private let fileExists: @Sendable (String) -> Bool
    private let home: String
    private let run: Runner

    public init(
        environment: [String: String],
        fileExists: @escaping @Sendable (String) -> Bool,
        home: String,
        run: @escaping Runner = CodexLocator.defaultRun
    ) {
        self.environment = environment
        self.fileExists = fileExists
        self.home = home
        self.run = run
    }

    public func candidates() -> [String] {
        var list: [String] = []
        if let o = environment["CODEX_COLLAB_CODEX"], !o.isEmpty { list.append(o) }
        for dir in (environment["PATH"] ?? "").split(separator: ":") where !dir.isEmpty {
            list.append("\(dir)/codex")
        }
        list += [
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.codex/packages/standalone/current/bin/codex",
            Self.chatGPTBundled,
        ]
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    public func locate() -> URL? {
        candidates().first(where: fileExists).map { URL(fileURLWithPath: $0) }
    }

    public func codexVersion(_ url: URL) async throws -> SemVer {
        let r = await run(url, ["--version"], .seconds(5))
        guard r.status == 0 else { throw SemVer.ParseError(text: "exit \(r.status)") }
        return try SemVer.parse(r.stdout)
    }

    /// 版の確認が 5 秒で終わらない・読めないときは notFound として扱う（使える codex とは言えないため）。
    /// `login status` は終了コードだけを見る。出力は読まない・記録しない。時間切れは notLoggedIn。
    public func checkHealth() async -> CodexHealth {
        guard let url = locate() else { return .notFound }
        guard let version = try? await codexVersion(url) else { return .notFound }
        guard version >= minimumCodex else { return .tooOld(version) }
        let login = await run(url, ["login", "status"], .seconds(5))
        return login.status == 0 ? .ok(url, version) : .notLoggedIn
    }

    public func userMessage(_ h: CodexHealth) -> String? {
        switch h {
        case .ok: return nil
        case .notFound:
            return "Codex が見つかりませんでした。ChatGPT アプリ（Codex 付き）か Codex アプリを入れて、一度開いてサインインしてから、新しい会話を始めてください。"
        case .tooOld(let v):
            return "入っている Codex が古いようです（見つかった版: \(v.major).\(v.minor).\(v.patch)、必要な版: \(minimumCodex.major).\(minimumCodex.minor).\(minimumCodex.patch) 以上）。ChatGPT アプリか Codex アプリを最新にしてから、新しい会話を始めてください。"
        case .notLoggedIn:
            return "Codex にログインしていません。ChatGPT アプリか Codex アプリを開いてサインインしてから、新しい会話を始めてください。"
        }
    }

    public static let defaultRun: Runner = { url, args, timeout in
        await withCheckedContinuation { (cont: CheckedContinuation<(status: Int32, stdout: String), Never>) in
            let p = Process()
            p.executableURL = url
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            DispatchQueue.global().async {
                do { try p.run() } catch { cont.resume(returning: (-1, "")); return }
                let timedOut = LockedFlag()
                let timer = DispatchWorkItem { timedOut.set(); p.terminate() }
                let secs = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                DispatchQueue.global().asyncAfter(deadline: .now() + secs, execute: timer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()
                cont.resume(returning: timedOut.value ? (-1, "") : (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
