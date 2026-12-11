import AppKit
import CollabCore
import SwiftUI

/// codex の作業を見せる窓。
///
/// - MCP サーバーが `open -g -a CodexCollab.app --args --socket <path>` で起こす。`--socket` が無ければ
///   `WindowSocket.path(environment:)`。
/// - ソケットに生きている待ち手がいる（別の窓が動いている）ときは、すぐ終わる。
/// - 窓は 1 つ。閉じたらアプリも終わる（次の依頼で MCP サーバーが起こし直す）。
@main
struct CodexCollabApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("codex の作業", id: "feed") {
            FeedView(controller: delegate.controller)
                .frame(minWidth: 420, minHeight: 360)
        }
        .defaultSize(width: 520, height: 640)

        Settings {
            SettingsView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = FeedController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let path = FeedController.socketPath(arguments: CommandLine.arguments,
                                             environment: ProcessInfo.processInfo.environment)
        do {
            try controller.start(path: path)
        } catch SocketError.addressInUse {
            // 別の窓が既に待っている。こちらは何もせず終わる。
            NSApp.terminate(nil)
        } catch {
            controller.startError = "待ち受けを始められませんでした（\(error)）"
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }
}

/// ソケットと表示をつなぐ。出来事は届いた順に main で畳む。
@MainActor
@Observable
final class FeedController {
    let model = FeedModel()
    var startError: String?

    @ObservationIgnored private var server: SocketServer?
    /// 依頼の持ち主（その依頼の出来事を送ってきた繋ぎ）。「止める」はここへ送る。
    @ObservationIgnored private var owners: [String: ConnectionID] = [:]

    static func socketPath(arguments: [String], environment: [String: String]) -> String {
        if let i = arguments.firstIndex(of: "--socket"), i + 1 < arguments.count, !arguments[i + 1].isEmpty {
            return arguments[i + 1]
        }
        return WindowSocket.path(environment: environment)
    }

    func start(path: String) throws {
        let server = SocketServer(path: path)
        try server.start(
            onEvent: { [weak self] event, conn in
                // DispatchQueue.main は届いた順を保つ。
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.receive(event, from: conn) }
                }
            },
            onDisconnect: { [weak self] conn in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.disconnected(conn) }
                }
            })
        self.server = server
    }

    func stop() {
        server?.stop()
        server = nil
    }

    func canStop(_ job: JobFeed) -> Bool {
        job.isActive && owners[job.id] != nil
    }

    func interrupt(_ jobID: String) {
        guard let conn = owners[jobID] else { return }
        server?.send(WireCommand(kind: "interrupt", job: jobID), to: conn)
    }

    private func receive(_ e: WireEvent, from conn: ConnectionID) {
        owners[e.job] = conn
        model.apply(e)
        if e.kind == .jobStarted, AppSettings.bringToFront {
            bringToFront()
        }
    }

    /// MCP サーバーが居なくなった。その繋ぎの動いている依頼は、もう終わりを知らせて来ないので失敗として閉じる。
    private func disconnected(_ conn: ConnectionID) {
        let orphaned = owners.filter { $0.value == conn }.map(\.key)
        for id in orphaned {
            owners[id] = nil
            if let job = model.job(id), job.isActive {
                model.apply(WireEvent(session: job.session, job: id, kind: .jobEnded,
                                      payload: ["jobId": .string(id), "status": "failed",
                                                "error": "Claude Code との繋がりが切れました"]))
            }
        }
    }

    private func bringToFront() {
        NSApp.activate()
        for w in NSApp.windows where w.isVisible && w.canBecomeMain {
            w.orderFrontRegardless()
        }
    }
}
