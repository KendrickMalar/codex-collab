import Foundation
import Testing
@testable import CollabCore

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")

private func makeClient(_ fixture: String, mode: String = "replay") -> AppServerClient {
    AppServerClient(
        executable: URL(fileURLWithPath: "/bin/bash"),
        arguments: [fixtures.appendingPathComponent("fake-app-server.sh").path,
                    fixtures.appendingPathComponent(fixture).path, mode],
        environment: ProcessInfo.processInfo.environment
    )
}

@Suite struct AppServerClientTests {
    @Test func feedSplitsAcrossChunks() {
        var r = JSONLineReader()
        #expect(r.feed(Data(#"{"a":1}"#.utf8) + Data("\n".utf8) + Data(#"{"b""#.utf8)).count == 1)
        let rest = r.feed(Data(":2}\n".utf8))
        #expect(rest.count == 1)
        #expect(String(decoding: rest[0], as: UTF8.self) == #"{"b":2}"#)
    }

    @Test func requestMatchesResponseById() async throws {
        let c = makeClient("turn-step123.ndjson", mode: "reverse")
        try await c.start()
        async let a = c.request("a", .object([:]))
        async let b = c.request("b", .object([:]))
        let (ra, rb) = try await (a, b)
        #expect(ra["method"]?.stringValue == "a")
        #expect(rb["method"]?.stringValue == "b")
        await c.stop()
    }

    @Test func notificationsStreamInOrder() async throws {
        let c = makeClient("turn-step123.ndjson")
        try await c.start()
        let total = try String(contentsOf: fixtures.appendingPathComponent("turn-step123.ndjson"), encoding: .utf8)
            .split(separator: "\n").count
        let collect = Task { () -> [String] in
            var methods: [String] = []
            for await m in c.inbound {
                if case .notification(let method, _) = m { methods.append(method) }
            }
            return methods
        }
        _ = try await c.request("initialize", .object([:]))
        _ = try await c.request("thread/start", .object([:]))
        _ = try await c.request("turn/start", .object([:]))
        let methods = await collect.value
        #expect(methods.count == total - 3)
        #expect(methods.first == "remoteControl/status/changed")
        #expect(methods.last == "turn/completed")
        await c.stop()
    }

    @Test func unknownMethodPassesThroughAsNotification() async throws {
        let c = makeClient("turn-step123.ndjson", mode: "unknown")
        try await c.start()
        let first = Task { () -> String? in
            for await m in c.inbound { if case .notification(let method, _) = m { return method } }
            return nil
        }
        _ = try await c.request("x", .object([:]))
        #expect(await first.value == "totally/unknown")
        await c.stop()
    }

    @Test func processExitFailsPendingRequests() async throws {
        let c = makeClient("turn-step123.ndjson", mode: "exit")
        try await c.start()
        do {
            _ = try await c.request("x", .object([:]))
            Issue.record("should have thrown")
        } catch let AppServerError.exited(status, stderr) {
            #expect(status == 3)
            #expect(stderr.contains("fake: dying"))
        }
        await c.stop()
    }

    @Test func grandchildHoldingPipesDoesNotHang() async throws {
        let c = makeClient("turn-step123.ndjson", mode: "grandchild")
        try await c.start()
        let clock = ContinuousClock()
        let t0 = clock.now
        do {
            _ = try await c.request("x", .object([:]))
            Issue.record("should have thrown")
        } catch AppServerError.exited(let status, _) {
            #expect(status == 3)
        }
        await c.stop()
        #expect(clock.now - t0 < .seconds(5))
    }
}

@Suite struct AppServerClientRespondErrorTests {
    @Test func respondErrorSendsJSONRPCError() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString)")
        var env = ProcessInfo.processInfo.environment
        env["FAKE_RECORD"] = record.path
        let c = AppServerClient(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [fixtures.appendingPathComponent("fake-app-server.sh").path, "/dev/null", "job"],
            environment: env)
        try await c.start()
        await c.respondError(id: .int(5), code: -32601, message: "method not supported")
        // stop は子を止めるので、fake が行を書き終えるのを先に待つ。
        var text = ""
        for _ in 0..<100 {
            text = (try? String(contentsOf: record, encoding: .utf8)) ?? ""
            if text.hasSuffix("\n") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await c.stop()
        let line = text.split(separator: "\n").first.map(String.init)
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(line).utf8))
        #expect(v == ["id": 5, "error": ["code": -32601, "message": "method not supported"]])
    }
}
