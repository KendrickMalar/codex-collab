import Foundation
import MCP

public let collabVersion = "0.0.1"

/// ping の返事（JSON 文字列）。A-8 の確かめに使う。
public func pingJSON(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
    let payload: [String: Any] = [
        "ok": true,
        "version": collabVersion,
        "path": environment["PATH"] ?? "",
        "pluginRoot": environment["CLAUDE_PLUGIN_ROOT"] ?? "",
        "pluginData": environment["CLAUDE_PLUGIN_DATA"] ?? "",
        "executable": Bundle.main.executablePath
            ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "",
    ]
    let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
}

public func makeServer(host: ToolHost = ToolHost()) async -> Server {
    let server = Server(
        name: "collab",
        version: collabVersion,
        capabilities: .init(tools: .init(listChanged: false))
    )
    let ping = Tool(
        name: "ping",
        description: "動作確認用。バージョンと環境を返す。",
        inputSchema: .object(["type": .string("object"), "properties": .object([:])])
    )
    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: [ping] + ToolHost.tools)
    }
    await server.withMethodHandler(CallTool.self) { params in
        if params.name == "ping" {
            return .init(content: [.text(text: pingJSON(), annotations: nil, _meta: nil)], isError: false)
        }
        if let r = await host.call(name: params.name, arguments: params.arguments) { return r }
        return .init(content: [.text(text: "知らない道具です: \(params.name)", annotations: nil, _meta: nil)], isError: true)
    }
    return server
}

/// ウィンドウからの命令を ToolHost へ渡す（interrupt → その依頼を止める）。`commands` が終わると返る。
@discardableResult
public func routeWindowCommands(link: WindowLink, host: ToolHost) -> Task<Void, Never> {
    Task {
        for await c in link.commands where c.kind == "interrupt" {
            await host.interrupt(jobId: c.job)
        }
    }
}

/// 標準入出力で MCP を動かす。依頼の出来事はウィンドウ（ソケット）へ流し、窓の「止める」を受ける。
/// 標準入力の終わり・SIGTERM で、走っている依頼を止めてから返る。
public func runStdioServer(environment: [String: String] = ProcessInfo.processInfo.environment) async throws {
    let link = WindowLink(environment: environment)
    let host = ToolHost(environment: environment, events: { link.enqueue($0) })
    let router = routeWindowCommands(link: link, host: host)
    let server = await makeServer(host: host)
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    term.setEventHandler {
        Task {
            await host.shutdownAll()
            await link.shutdown()
            exit(0)
        }
    }
    term.resume()
    try await server.start(transport: StdioTransport())
    await server.waitUntilCompleted()
    await host.shutdownAll()
    await link.shutdown()
    router.cancel()
    term.cancel()
}
