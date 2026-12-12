import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    #if canImport(System)
        import System
    #else
        @preconcurrency import SystemPackage
    #endif
#endif

private struct CorrelationCase: Sendable, CustomTestStringConvertible {
    let raw: String
    let id: Value
    let code: Int

    var testDescription: String { "\(raw.prefix(140)) (\(raw.utf8.count) bytes)" }
}

private let errorCases: [CorrelationCase] = [
    .init(
        raw: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x","_meta":{"n":9223372036854775808}}}"#,
        id: 2, code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"arguments","method":"tools/call","params":{"name":"x","arguments":{"n":-9223372036854775809}}}"#,
        id: "arguments", code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"typed","method":"tools/call","params":{"name":17}}"#,
        id: "typed", code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":\#(Int.max),"method":"ping","params":{"_meta":{"n":9223372036854775808}}}"#,
        id: .int(Int.max), code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"ping","method":"ping","params":{"unused":9223372036854775808}}"#,
        id: "ping", code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"fallback","method":"tools/call","params":{"name":"x","arguments":{"n":1e400}}}"#,
        id: "fallback", code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"deep","method":"tools/call","params":{"name":"x","arguments":{"n":\#(String(repeating: "[", count: 128))9223372036854775808\#(String(repeating: "]", count: 128))}}}"#,
        id: "deep", code: -32602),
    .init(
        raw: #"{"jsonrpc":"2.0","id":"large","method":"tools/call","params":{"name":"x","arguments":{"padding":"\#(String(repeating: "x", count: 1_048_576))","n":9223372036854775808}}}"#,
        id: "large", code: -32602),
    .init(raw: #"{"jsonrpc":"2.0","id":2,"method":"ping""#, id: .null, code: -32700),
    .init(raw: #"{"jsonrpc":"2.0","id":"invalid","method":17}"#, id: "invalid", code: -32600),
    .init(raw: #"{"jsonrpc":"2.0","id":2}"#, id: 2, code: -32600),
    .init(raw: #"{"jsonrpc":"2.0","id":9223372036854775808,"method":"ping"}"#, id: .null, code: -32600),
    .init(raw: #"{"jsonrpc":"2.0","id":-9223372036854775809,"method":"ping"}"#, id: .null, code: -32600),
    .init(raw: #"{"other":9223372036854775808}"#, id: .null, code: -32600),
    .init(raw: "17", id: .null, code: -32600),
    .init(raw: "[]", id: .null, code: -32600),
]

private let unreadableNotification =
    #"{"jsonrpc":"2.0","method":"notifications/initialized","params":{"_meta":{"n":9223372036854775808}}}"#

private let unreadableResponseMembers = [
    #""result":{"n":9223372036854775808}"#,
    #""error":{"code":-32603,"message":"failed","data":{"n":-9223372036854775809}}"#,
    #""error":17"#,
]

private let responsesWithUnreadableIDs = [
    #"{"jsonrpc":"2.0","id":true,"error":17}"#,
    #"{"jsonrpc":"2.0","id":1.5,"result":{}}"#,
    #"{"jsonrpc":"2.0","id":9223372036854775808,"error":17}"#,
]

private let interleavedHTTPMessages = (unreadableResponseMembers + [#""result":{"n":1e400}"#]).map {
    #"{"jsonrpc":"2.0","id":7,\#($0)}"#
} + [
    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7,"n":9223372036854775808}}"#,
    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7,"reason":17}}"#,
]

private let mixedBatch = """
    [{"jsonrpc":"2.0","id":"good","method":"ping"},
     {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x","arguments":{"n":9223372036854775808}}},
     17,\(unreadableNotification),{"jsonrpc":"2.0","id":"server","error":17}]
    """.replacingOccurrences(of: "\n", with: "")

private let httpHeaders = [
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
    HTTPHeaderName.protocolVersion: Version.latestHandshake,
]

private let initializeRequest =
    #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#

@Suite("Request error correlation", .timeLimit(.minutes(2)))
struct RequestErrorCorrelationTests {
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("Stdio correlates request and parse errors", arguments: errorCases)
        fileprivate func stdioError(_ example: CorrelationCase) async throws {
            let messages = try await stdioExchange(example.raw, replyCount: 1)
            expectError(try #require(messages.first), id: example.id, code: example.code)
        }

        @Test("A mixed stdio batch answers its valid request and correlates each error")
        func stdioMixedBatch() async throws {
            let messages = try await stdioExchange(mixedBatch, replyCount: 1)
            let replies = try #require(messages.first?.arrayValue)
            try #require(replies.count == 3)
            expectWire(replies[0], matches: ["jsonrpc": "2.0", "id": "good", "result": [:]])
            expectError(replies[1], id: 2, code: -32602)
            expectError(replies[2], id: .null, code: -32600)
        }

        @Test("Unreadable notifications and responses are silent on stdio", arguments: [false, true])
        func stdioSilentMessages(batched: Bool) async throws {
            let inputs = [unreadableNotification] + responsesWithUnreadableIDs + unreadableResponseMembers.map {
                #"{"jsonrpc":"2.0","id":"server",\#($0)}"#
            }
            for input in inputs {
                let messages = try await stdioExchange(batched ? "[\(input)]" : input, replyCount: 0)
                #expect(messages.isEmpty)
            }
        }
    #endif

    @Test("HTTP errors complete the carrying POST with the original ID", arguments: errorCases, [false, true])
    fileprivate func httpError(_ example: CorrelationCase, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { _, post in
            let response = try await withinDeadline { await post(httpRequest(example.raw)) }
            let messages = try await httpMessages(response)
            try #require(messages.count == 1)
            expectError(messages[0], id: example.id, code: example.code)
        }
    }

    @Test("Streamable HTTP rejects array POSTs", arguments: [
        mixedBatch, "[\(unreadableNotification)]", #"[17, {"id":null}]"#,
    ], [false, true])
    func httpBatch(_ raw: String, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { _, post in
            let response = try await withinDeadline { await post(httpRequest(raw)) }
            #expect(response.statusCode == 400)
            let messages = try await httpMessages(response)
            try #require(messages.count == 1)
            expectError(messages[0], id: .null, code: -32600)
        }
    }

    @Test("HTTP notifications are acknowledged without a response body", arguments: [
        unreadableNotification, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
    ], [false, true])
    func httpNotification(_ raw: String, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { _, post in
            let response = try await withinDeadline { await post(httpRequest(raw)) }
            #expect(response.statusCode == 202)
            #expect(response.bodyData == nil)
        }
    }

    @Test("HTTP delivery of an unreadable response or cancellation preserves the in-flight request",
        arguments: interleavedHTTPMessages, [false, true])
    func httpPreservesInFlightRequest(_ raw: String, stateful: Bool) async throws {
        try await expectInFlightRequestCompletes(after: raw, stateful: stateful)
    }

    #if os(Linux)
        @Test("Stateless HTTP ignores cancellation when normalization selects a different target")
        func httpIgnoresDisagreeingCancellation() async throws {
            // JSONDecoder reads the first params member and JSONSerialization keeps the last on Linux.
            let raw = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7},"params":{"requestId":8}}"#
            try await expectInFlightRequestCompletes(after: raw, stateful: false)
        }
    #endif

    private func expectInFlightRequestCompletes(after raw: String, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { server, post in
            let headers = httpHeaders.merging([HTTPHeaderName.authorization: "Bearer correlation-test"]) { _, new in new }
            let (entered, enteredContinuation) = AsyncStream<String?>.makeStream()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            defer {
                enteredContinuation.finish()
                releaseContinuation.finish()
            }
            await server.setHandler(for: CallTool.self) { _, context in
                enteredContinuation.yield(context.httpRequest?.path)
                for await _ in release { break }
                return .init(content: [.text("ok")])
            }
            let original = Task {
                await post(httpRequest(
                    #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"x"}}"#,
                    path: "/original", headers: headers))
            }
            defer { original.cancel() }

            let path = try await withinDeadline {
                var iterator = entered.makeAsyncIterator()
                return try #require(await iterator.next())
            }
            #expect(path == "/original")
            let delivery = try await withinDeadline {
                await post(httpRequest(raw, path: "/delivery", headers: headers))
            }
            #expect(delivery.statusCode == 202)
            #expect(delivery.bodyData == nil)

            releaseContinuation.yield(())
            let response = try await withinDeadline { await original.value }
            let messages = try await httpMessages(response)
            try #require(messages.count == 1)
            expectWire(messages[0], matches: [
                "jsonrpc": "2.0", "id": 7,
                "result": ["content": [["type": "text", "text": "ok"]]],
            ])
            #expect(messages[0].objectValue?["error"] == nil)
        }
    }

    @Test("HTTP acknowledges responses whose IDs cannot be read", arguments: responsesWithUnreadableIDs, [false, true])
    func httpResponseWithUnreadableID(_ raw: String, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { _, post in
            let response = try await withinDeadline { await post(httpRequest(raw)) }
            #expect(response.statusCode == 202)
            #expect(response.bodyData == nil)
        }
    }

    @Test("Unmatched unreadable responses are logged without peer values", arguments: [false, true])
    func unreadableUnmatchedResponseDiagnostic(batched: Bool) async throws {
        let logs = CapturingLogHandler(minimumLevel: .error)
        let logger = Logger(label: "correlation-test") { _ in logs }
        let (client, transport) = InMemoryTransport.makePair(logger: logger)
        let peer = RawPeer(client)
        let server = await makeServer()
        try await server.start(transport: transport)
        try await peer.start()
        let raw = #"{"jsonrpc":"2.0","id":"private-id","error":"private-payload"}"#
        try await peer.send(batched ? "[\(raw)]" : raw)
        try await peer.sync("sentinel")
        #expect(logs.messages == ["Error decoding response"])
        #expect(logs.entries.first?.metadata.isEmpty == true)
        await peer.stop()
        await server.stop()
    }

    @Test("HTTP answers a missing or invalid response version with 400", arguments: [
        #"{"id":"server","error":17}"#,
        #"{"jsonrpc":"1.0","id":"server","result":{}}"#,
        #"{"id":true,"error":17}"#,
        #"{"jsonrpc":"1.0","id":true,"error":17}"#,
    ], [false, true])
    func httpUnreadableVersion(_ raw: String, stateful: Bool) async throws {
        try await withHTTPServer(stateful: stateful) { _, post in
            let response = try await withinDeadline { await post(httpRequest(raw)) }
            #expect(response.statusCode == 400)
            let messages = try await httpMessages(response)
            try #require(messages.count == 1)
            expectError(messages[0], id: .null, code: -32600)
        }
    }

    @Test("Invalid initialize parameters leave no session and allow retry", arguments: [
        #"{"jsonrpc":"2.0","id":"failed","method":"initialize","params":{"clientInfo":17}}"#,
        #"{"jsonrpc":"2.0","id":"failed","method":"initialize","params":{"_meta":{"n":9223372036854775808}}}"#,
    ])
    func httpInitializeRetry(_ raw: String) async throws {
        let transport = StatefulHTTPServerTransport()
        let server = await makeServer()
        try await server.start(transport: transport)
        do {
            let failed = await transport.handleRequest(httpRequest(raw))
            #expect(failed.headers[HTTPHeaderName.sessionID] == nil)
            let errors = try await httpMessages(failed)
            try #require(errors.count == 1)
            expectError(errors[0], id: "failed", code: -32602)
            #expect(await transport.httpRequest(for: "failed") == nil)

            let retried = await transport.handleRequest(httpRequest(initializeRequest))
            #expect(retried.headers[HTTPHeaderName.sessionID] != nil)
            let replies = try await httpMessages(retried)
            try #require(replies.count == 1)
            #expect(replies[0].objectValue?["id"] == "init")
            #expect(replies[0].objectValue?["result"] != nil)
            #expect(replies[0].objectValue?["error"] == nil)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test("Stateless HTTP preserves a request ID when its params cannot be read during header validation")
    func statelessUnreadableArguments() async throws {
        let raw =
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"x","arguments":{"n":9223372036854775808},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        var headers = httpHeaders
        headers[HTTPHeaderName.protocolVersion] = "2026-07-28"
        headers[MCPRequestHeaders.method] = "tools/call"
        headers[MCPRequestHeaders.name] = "x"
        let request = HTTPRequest(method: "POST", headers: headers, body: Data(raw.utf8))
        try await withHTTPServer(stateful: false) { _, post in
            let response = try await withinDeadline { await post(request) }
            let replies = try await httpMessages(response)
            try #require(replies.count == 1)
            expectError(replies[0], id: 7, code: -32602)
        }
    }
}

private func expectError(_ reply: Value, id: Value, code: Int) {
    expectWire(reply, matches: ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code)]])
    #expect(reply.objectValue?["result"] == nil)
}

private func makeServer() async -> Server {
    let server = Server(info: .init(name: "correlation-test", version: "1"), capabilities: .init(tools: .init()))
    await server.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("ok")]) }
    return server
}

private func withinDeadline<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    switch await outcome(within: .seconds(30), operation) {
    case .returned(let value): return value
    case .threw(let error): throw error
    case .timedOut: throw MCPError.internalError("Response did not complete")
    }
}

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    private func stdioExchange(_ raw: String, replyCount: Int) async throws -> [Value] {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            for descriptor in [input, writer, reader, output] { try? descriptor.close() }
        }
        let transport = StdioTransport(input: input, output: output)
        let peer = RawPeer(StdioTransport(input: reader, output: writer))
        let server = await makeServer()
        do {
            try await server.start(transport: transport)
            try await peer.start()
            try await peer.send(raw)
            if replyCount == 1 {
                try #require(await peer.first { _ in true } != nil)
            }
            try await peer.sync("sentinel")
            try #require(await eventually { await server.inFlightErrorReplyCount == 0 })
            try await peer.sync("drained")
            let replies = await peer.received.filter {
                let id = $0.objectValue?["id"]
                return id != "sentinel" && id != "drained"
            }
            #expect(replies.count == replyCount)
            await server.stop()
            await peer.stop()
            return replies
        } catch {
            await server.stop()
            await peer.stop()
            throw error
        }
    }
#endif

private func httpRequest(_ raw: String, path: String = "/mcp", headers: [String: String] = httpHeaders) -> HTTPRequest {
    HTTPRequest(method: "POST", headers: headers, body: Data(raw.utf8), path: path)
}

private func withHTTPServer(
    stateful: Bool,
    _ operation: (Server, @Sendable @escaping (HTTPRequest) async -> HTTPResponse) async throws -> Void
) async throws {
    let server = await makeServer()
    let transport: any Transport
    let post: @Sendable (HTTPRequest) async -> HTTPResponse
    if stateful {
        let stateful = StatefulHTTPServerTransport(validators: [])
        transport = stateful
        post = { await stateful.handleRequest($0) }
    } else {
        let stateless = StatelessHTTPServerTransport()
        transport = stateless
        post = { await stateless.handleRequest($0) }
    }
    try await server.start(transport: transport)
    do {
        try await operation(server, post)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

private func httpMessages(_ response: HTTPResponse) async throws -> [Value] {
    if case .stream(let stream) = response.body {
        return try await withinDeadline {
            var messages: [Value] = []
            for try await chunk in stream {
                for line in String(decoding: chunk, as: UTF8.self).split(separator: "\n") where line.hasPrefix("data: ") {
                    let payload = line.dropFirst(6)
                    if !payload.isEmpty { messages.append(try wireJSON(String(payload))) }
                }
            }
            return messages
        }
    }
    return try response.bodyData.map { [try JSONDecoder().decode(Value.self, from: $0)] } ?? []
}
