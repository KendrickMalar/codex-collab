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

public func makeServer() async -> Server {
    let server = Server(
        name: "collab",
        version: collabVersion,
        capabilities: .init(tools: .init(listChanged: false))
    )
    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: [
            Tool(
                name: "ping",
                description: "動作確認用。バージョンと環境を返す。",
                inputSchema: .object(["type": .string("object"), "properties": .object([:])])
            )
        ])
    }
    await server.withMethodHandler(CallTool.self) { params in
        switch params.name {
        case "ping":
            return .init(content: [.text(text: pingJSON(), annotations: nil, _meta: nil)], isError: false)
        default:
            return .init(content: [.text(text: "unknown tool: \(params.name)", annotations: nil, _meta: nil)], isError: true)
        }
    }
    return server
}

public func runStdioServer() async throws {
    let server = await makeServer()
    try await server.start(transport: StdioTransport())
    await server.waitUntilCompleted()
}
