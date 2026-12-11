import CollabMCP
import Foundation

let args = CommandLine.arguments.dropFirst()
switch args.first {
case "--version":
    print(collabVersion)
case "serve":
    try await runStdioServer()
default:
    FileHandle.standardError.write(Data("usage: collab-mcp serve | --version\n".utf8))
    exit(2)
}
