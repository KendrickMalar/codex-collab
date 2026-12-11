import CollabCore
import SwiftUI

/// 窓の中身: 左に同じ起動の間の履歴（F-18）、右に選んだ依頼（既定は今の依頼）。
struct FeedView: View {
    let controller: FeedController
    @State private var selected: String?
    @AppStorage(AppSettings.bringToFrontKey) private var bringToFront = true

    private var model: FeedModel { controller.model }

    /// 見せる依頼: 選んだもの → 今のもの → 最後のもの。
    private var shown: JobFeed? {
        selected.flatMap(model.job) ?? model.current ?? model.jobs.last
    }

    var body: some View {
        Group {
            if let err = controller.startError {
                ContentUnavailableView(err, systemImage: "exclamationmark.triangle")
            } else if model.jobs.isEmpty {
                VStack(spacing: 12) {
                    ContentUnavailableView("待機中 — codex への依頼はまだありません", systemImage: "hourglass")
                    Toggle("作業が始まったら前に出す", isOn: $bringToFront)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .padding(.bottom, 16)
                }
            } else {
                HSplitView {
                    history
                        .frame(minWidth: 120, idealWidth: 150, maxWidth: 220)
                    if let job = shown {
                        JobDetail(job: job, revision: model.revision, canStop: controller.canStop(job)) {
                            controller.interrupt(job.id)
                        }
                        .frame(minWidth: 280)
                    }
                }
            }
        }
        .onChange(of: model.current?.id) { _, new in
            // 新しい依頼が始まったら、それを見せる。
            if new != nil { selected = nil }
        }
    }

    private var history: some View {
        VStack(spacing: 0) {
            List(selection: $selected) {
                Section(model.isIdle ? "待機中" : "作業中") {
                    ForEach(model.jobs.reversed()) { job in
                        HistoryRow(job: job).tag(job.id)
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            Toggle("始まったら前に出す", isOn: $bringToFront)
                .toggleStyle(.checkbox)
                .font(.caption)
                .padding(8)
        }
    }
}

private struct HistoryRow: View {
    let job: JobFeed

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !job.title.isEmpty {
                Text(job.title)
                    .font(.callout)
                    .lineLimit(2)
                    .help(job.prompt ?? "")
            }
            HStack(spacing: 6) {
                StatusLabel(status: job.status)
                Text(job.startedAt, format: .dateTime.hour().minute().second())
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption)
        }
    }
}

struct StatusLabel: View {
    let status: String

    var body: some View {
        let (text, color): (String, Color) = switch status {
        case "running": ("実行中", .blue)
        case "needs_approval": ("承認待ち", .orange)
        case "completed": ("完了", .green)
        case "failed": ("失敗", .red)
        case "interrupted": ("中断", .gray)
        default: (status, .secondary)
        }
        Label(text, systemImage: "circle.fill")
            .labelStyle(StatusDotStyle(color: color))
    }
}

private struct StatusDotStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(color).imageScale(.small)
            configuration.title
        }
    }
}

/// 依頼 1 本の流れ。末尾へ自動で送る。
private struct JobDetail: View {
    let job: JobFeed
    let revision: Int
    let canStop: Bool
    let onStop: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                StatusLabel(status: job.status).font(.headline)
                Text(job.startedAt, format: .dateTime.hour().minute().second())
                    .foregroundStyle(.secondary)
                    .font(.callout.monospacedDigit())
                Spacer()
                Button("止める", systemImage: "stop.fill", action: onStop)
                    .disabled(!canStop)
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(job.entries.enumerated()), id: \.offset) { _, entry in
                            EntryView(entry: entry)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: revision) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: job.id) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

private struct EntryView: View {
    let entry: Entry

    /// 出力は末尾だけ見せる（長い出力で描画が重くならないように）。全文は Claude Code 側の答えにある。
    private static let outputTail = 20_000

    var body: some View {
        switch entry {
        case .message(_, let text):
            Text(MessageText.render(text))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .command(_, let command, let output, let exitCode):
            VStack(alignment: .leading, spacing: 4) {
                Text("$ " + command)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                if !output.isEmpty {
                    Text(Self.tail(output))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
                if let code = exitCode, code != 0 {
                    Text("終了コード \(code)").font(.caption).foregroundStyle(.red)
                }
            }
        case .approval(let text):
            Label(text, systemImage: "hand.raised.fill")
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
        case .marker(let text):
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private static func tail(_ s: String) -> String {
        guard s.utf8.count > outputTail * 2 else { return s }
        return "…（前を省きました）\n" + String(s.unicodeScalars.suffix(outputTail))
    }
}

/// codex の発言の見せ方。行の中の Markdown（太字・コード・リンク）だけを解き、改行はそのまま残す。
/// ``` だけの行（コードの囲み）は消す。解けなければ素の文字にする。
enum MessageText {
    static func render(_ text: String) -> AttributedString {
        let stripped = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !isFence($0) }
            .joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: stripped, options: options)) ?? AttributedString(text)
    }

    /// ``` で始まり、後ろが言語名だけ（空白を含まない）の行。
    private static func isFence(_ line: Substring) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("```") else { return false }
        let rest = t.drop(while: { $0 == "`" })
        return !rest.contains(" ")
    }
}
