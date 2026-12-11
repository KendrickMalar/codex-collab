import CollabCore
import CollabMCP
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "--version":
    print(collabVersion)
case "serve":
    try await runStdioServer()
    exit(0)
case "hook" where args.count >= 2:
    // hook は何があっても終了 0。標準出力には JSON だけを出す。
    let env = ProcessInfo.processInfo.environment
    let stdin = FileHandle.standardInput.readDataToEndOfFile()
    var out: String?
    switch args[1] {
    case "session-start": out = await Hooks.sessionStart(env: env)
    case "user-prompt-submit": out = Hooks.userPromptSubmit(stdin: stdin, env: env)
    default: break
    }
    if let out, !out.isEmpty { print(out) }
    exit(0)
default:
    FileHandle.standardError.write(Data("usage: collab-mcp serve | hook <name> | --version\n".utf8))
    exit(2)
}
