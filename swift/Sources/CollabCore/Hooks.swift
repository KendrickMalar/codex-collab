import Foundation

/// n 回目（1 始まり）のターンで念押しを出すか。
public func nudgeDue(count: Int, every: Int = 4) -> Bool {
    every > 0 && count > 0 && count % every == 0
}

public enum Hooks {
    static let fallbackSessionStart = "利用者は非エンジニアです。繰り返しそうな手順や別に任せたい作業が出たら、応答の末尾で 1 件だけスキル／サブエージェント化を提案してください。重い調査や別視点の点検は codex_start と codex_wait で codex に頼めます。利用者にターミナルの操作を頼まないでください。"
    static let fallbackNudge = "提案の候補があれば応答の末尾に 1 件だけ添える。無ければ何もしない。"

    /// session_id を [A-Za-z0-9_-] だけにして 100 文字までに切る。空になれば nil。
    public static func sanitizeSessionID(_ raw: String) -> String? {
        let s = String(raw.unicodeScalars.filter {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90)
                || ($0.value >= 97 && $0.value <= 122) || $0 == "_" || $0 == "-"
        }.prefix(100).map(Character.init))
        return s.isEmpty ? nil : s
    }

    public static func output(event: String, context: String) -> String {
        let obj: [String: Any] = ["hookSpecificOutput": ["hookEventName": event, "additionalContext": context]]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "" }
        return s
    }

    static func readPrompt(_ name: String, env: [String: String], fallback: String) -> String {
        if let root = env["CLAUDE_PLUGIN_ROOT"],
           let t = try? String(contentsOfFile: "\(root)/prompts/\(name)", encoding: .utf8),
           !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        return fallback
    }

    /// 健全性の確認を limit 秒で打ち切る。超えたら nil（警告なし）。
    /// グループの join を待たない競争。check が取り消しに応えなくても limit で返る。
    static func healthMessage(limit: Duration, check: @escaping @Sendable () async -> String?) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let once = OnceFlag()
            Task { let r = await check(); if once.claim() { cont.resume(returning: r) } }
            Task { try? await Task.sleep(for: limit); if once.claim() { cont.resume(returning: nil) } }
        }
    }

    /// session-start の出力 JSON。
    public static func sessionStart(
        env: [String: String],
        health: @escaping @Sendable () async -> String? = {
            let l = CodexLocator(environment: ProcessInfo.processInfo.environment,
                                 fileExists: { FileManager.default.isExecutableFile(atPath: $0) },
                                 home: NSHomeDirectory())
            return l.userMessage(await l.checkHealth())
        },
        limit: Duration = .seconds(3)
    ) async -> String {
        var text = readPrompt("session-start.md", env: env, fallback: fallbackSessionStart)
        if let warn = await healthMessage(limit: limit, check: health) {
            text += "\n\n【codex の状態】利用者に次の内容を平易に伝えてください: \(warn)"
        }
        return output(event: "SessionStart", context: text)
    }

    /// user-prompt-submit。出すべきときだけ JSON を返し、そうでなければ nil。
    public static func userPromptSubmit(stdin: Data, env: [String: String], now: Date = Date()) -> String? {
        guard let dataDir = env["CLAUDE_PLUGIN_DATA"], !dataDir.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
              let raw = obj["session_id"] as? String,
              let sid = sanitizeSessionID(raw) else { return nil }
        let fm = FileManager.default
        let dir = "\(dataDir)/turns"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        prune(dir: dir, now: now)
        let path = "\(dir)/\(sid)"
        let prev = (try? String(contentsOfFile: path, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let count = prev + 1
        try? String(count).write(toFile: path, atomically: true, encoding: .utf8)
        guard nudgeDue(count: count) else { return nil }
        return output(event: "UserPromptSubmit", context: readPrompt("nudge.md", env: env, fallback: fallbackNudge))
    }

    /// 7 日より古い数えを消す（最大 200 件を見る）。
    static func prune(dir: String, now: Date) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for n in names.prefix(200) {
            let p = "\(dir)/\(n)"
            if let m = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date,
               now.timeIntervalSince(m) > 7 * 86400 { try? fm.removeItem(atPath: p) }
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
