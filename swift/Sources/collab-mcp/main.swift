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
    // Task 8 で中身を入れる。今は何も出さずに 0 で終える。
    exit(0)
default:
    FileHandle.standardError.write(Data("usage: collab-mcp serve | hook <name> | --version\n".utf8))
    exit(2)
}
