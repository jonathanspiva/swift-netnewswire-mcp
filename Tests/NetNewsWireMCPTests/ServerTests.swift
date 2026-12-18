import Foundation
import Testing
import MCP
@testable import NetNewsWireMCPLib

// MARK: - Protocol-level tests
//
// These drive the real server (`makeServer`) with an MCP `Client` over the SDK's
// in-memory transport, so they cover the initialize handshake, handler
// registration, and JSON-RPC encoding, not just the handler functions.

/// Connects a client to a fresh server, runs `body`, then tears both down.
private func withConnectedClient(
    database: Result<NNWDatabase, any Error>,
    mode: Client.ProtocolMode = .automatic,
    _ body: (Client, Client.ConnectionInfo) async throws -> Void
) async throws {
    let server = await makeServer(database: database)
    let client = Client(
        name: "netnewswire-tests",
        version: "1.0.0",
        configuration: Client.Configuration(protocolMode: mode)
    )
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let initResult = try await client.connect(transport: clientTransport)
    do {
        try await body(client, initResult)
    } catch {
        await client.disconnect()
        await server.stop()
        throw error
    }
    await client.disconnect()
    await server.stop()
}

/// Calls a tool and returns the full result (the SDK's convenience overload
/// drops `structuredContent`).
private func call(_ client: Client, _ name: String, _ arguments: [String: Value]? = nil) async throws -> CallTool.Result {
    try await client.callTool(name: name, arguments: arguments)
}

private func text(of result: CallTool.Result) -> String? {
    result.content.first?.textValue
}

@Suite struct `Protocol negotiation` {
    private func checkInfo(_ info: Client.ConnectionInfo) throws {
        #expect(info.capabilities.tools != nil)
        let instructions = try #require(info.instructions)
        #expect(instructions.contains("read-only"))
        #expect(instructions.contains("list_feeds"))
    }

    @Test func `serves 2026-07-28 without a handshake by default`() async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db)) { _, info in
                #expect(info.isStateless)
                #expect(info.protocolVersion == Version.stateless[0])
                #expect(info.serverInfo?.name == "netnewswire-mcp")
                #expect(info.serverInfo?.title == "NetNewsWire")
                #expect(info.serverInfo?.version == serverVersion)
                try checkInfo(info)
            }
        }
    }

    @Test func `still serves 2025-11-25 clients through initialize`() async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db), mode: .handshake) { _, info in
                #expect(!info.isStateless)
                #expect(info.protocolVersion == Version.latestHandshake)
                #expect(info.serverInfo?.name == "netnewswire-mcp")
                #expect(info.serverInfo?.version == serverVersion)
                try checkInfo(info)
            }
        }
    }
}

@Suite struct `Tool listing` {
    @Test func `lists every tool, all annotated read-only and closed-world`() async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db)) { client, _ in
                let listing = try await client.listTools()
                let tools = listing.tools
                #expect(listing.nextCursor == nil)
                #expect(tools.map(\.name) == ToolHandlers.allTools.map(\.name))
                #expect(tools.count == 7)
                for tool in tools {
                    #expect(tool.title?.isEmpty == false, "\(tool.name) has no title")
                    #expect(tool.description?.isEmpty == false, "\(tool.name) has no description")
                    #expect(tool.annotations.readOnlyHint == true, "\(tool.name)")
                    #expect(tool.annotations.destructiveHint == false, "\(tool.name)")
                    #expect(tool.annotations.openWorldHint == false, "\(tool.name)")
                    #expect(tool.inputSchema.objectValue?["type"] == .string("object"), "\(tool.name)")
                    #expect(tool.outputSchema?.objectValue?["type"] == .string("object"), "\(tool.name)")
                }
            }
        }
    }

    @Test func `required inputs are declared as properties`() {
        for tool in ToolHandlers.allTools {
            let schema = tool.inputSchema.objectValue ?? [:]
            let properties = schema["properties"]?.objectValue ?? [:]
            let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            for name in required {
                #expect(properties[name] != nil, "\(tool.name) requires undeclared '\(name)'")
            }
        }
    }
}

@Suite struct `Structured output contract` {
    /// One successful call per tool against the fixture.
    static let calls: [(String, [String: Value])] = [
        ("list_accounts", [:]),
        ("list_feeds", ["account": "2_iCloud"]),
        ("list_starred_articles", ["account": "2_iCloud"]),
        ("list_recent_articles", ["account": "2_iCloud", "limit": 2]),
        ("get_article", ["account": "2_iCloud", "article_id": "a1"]),
        ("get_article", ["account": "2_iCloud", "article_id": "a3", "format": "text"]),
        ("search_articles", ["account": "2_iCloud", "query": "swift"]),
        ("get_article_count", ["account": "2_iCloud"]),
    ]

    @Test(arguments: calls)
    func `structuredContent matches the declared outputSchema`(name: String, arguments: [String: Value]) async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db)) { client, _ in
                let result = try await call(client, name, arguments)
                #expect(result.isError != true, "\(name): \(text(of: result) ?? "")")
                let structured = try #require(result.structuredContent, "\(name) returned no structuredContent")
                let tool = try #require(ToolHandlers.allTools.first { $0.name == name })
                let schema = try #require(tool.outputSchema)
                let violations = SchemaCheck.violations(of: structured, against: schema)
                #expect(violations.isEmpty, "\(name): \(violations.joined(separator: "; "))")
                #expect(text(of: result)?.isEmpty == false, "\(name) has no text content")
            }
        }
    }
}

@Suite struct `Tool calls over the protocol` {
    @Test func `unknown tool returns an error result, not a protocol failure`() async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db)) { client, _ in
                let result = try await call(client, "nonexistent_tool")
                #expect(result.isError == true)
                #expect(text(of: result)?.contains("Unknown tool") == true)
            }
        }
    }

    @Test func `missing required argument is reported to the model`() async throws {
        try await withFixture { _, db in
            try await withConnectedClient(database: .success(db)) { client, _ in
                let result = try await call(client, "get_article", ["account": "2_iCloud"])
                #expect(result.isError == true)
                #expect(text(of: result)?.contains("article_id") == true)
            }
        }
    }

    @Test func `startup failure still lists tools and explains Full Disk Access`() async throws {
        let failure: Result<NNWDatabase, any Error> = .failure(NNWError.accountsNotFound("/nowhere"))
        try await withConnectedClient(database: failure) { client, _ in
            let tools = try await client.listTools().tools
            #expect(tools.count == ToolHandlers.allTools.count)
            for tool in tools {
                let result = try await call(client, tool.name)
                #expect(result.isError == true, "\(tool.name)")
                #expect(text(of: result)?.contains("Full Disk Access") == true, "\(tool.name)")
            }
        }
    }
}

// MARK: - Minimal JSON Schema checker
//
// Covers the subset the output schemas use: `type` (single or array, incl.
// "null"), `properties`, `required`, and `items`. Enough to catch a handler
// that drifts from its declared schema, which strict clients reject.

enum SchemaCheck {
    static func violations(of value: Value, against schema: Value, path: String = "$") -> [String] {
        guard let schema = schema.objectValue else { return [] }
        var problems: [String] = []

        if let typeSpec = schema["type"] {
            let allowed = typeSpec.arrayValue?.compactMap(\.stringValue) ?? [typeSpec.stringValue].compactMap { $0 }
            if !allowed.contains(where: { matches(value, type: $0) }) {
                return ["\(path): expected \(allowed.joined(separator: "|")), got \(describe(value))"]
            }
        }

        if case .object(let object) = value {
            for key in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where object[key] == nil {
                problems.append("\(path): missing required '\(key)'")
            }
            for (key, subschema) in schema["properties"]?.objectValue ?? [:] {
                if let child = object[key] {
                    problems += violations(of: child, against: subschema, path: "\(path).\(key)")
                }
            }
        }

        if case .array(let items) = value, let itemSchema = schema["items"] {
            for (index, item) in items.enumerated() {
                problems += violations(of: item, against: itemSchema, path: "\(path)[\(index)]")
            }
        }
        return problems
    }

    private static func matches(_ value: Value, type: String) -> Bool {
        switch (type, value) {
        case ("object", .object), ("array", .array), ("string", .string),
             ("boolean", .bool), ("null", .null), ("integer", .int), ("number", .int), ("number", .double):
            true
        case ("integer", .double(let d)):
            d == d.rounded()
        default:
            false
        }
    }

    private static func describe(_ value: Value) -> String {
        switch value {
        case .object: "object"
        case .array: "array"
        case .string: "string"
        case .bool: "boolean"
        case .null: "null"
        case .int: "integer"
        case .double: "number"
        }
    }
}

@Suite struct `Schema checker` {
    let schema: Value = .object([
        "type": "object",
        "required": ["id"],
        "properties": .object([
            "id": .object(["type": "string"]),
            "count": .object(["type": .array(["integer", "null"])]),
            "tags": .object(["type": "array", "items": .object(["type": "string"])]),
        ]),
    ])

    @Test func `accepts a conforming value`() {
        let value: Value = .object(["id": "x", "count": .null, "tags": ["a", "b"]])
        #expect(SchemaCheck.violations(of: value, against: schema).isEmpty)
    }

    @Test func `flags missing required, wrong types, and bad array items`() {
        let value: Value = .object(["count": "three", "tags": ["a", 1]])
        let problems = SchemaCheck.violations(of: value, against: schema)
        #expect(problems.contains { $0.contains("missing required 'id'") })
        #expect(problems.contains { $0.contains("$.count") })
        #expect(problems.contains { $0.contains("$.tags[1]") })
    }
}

// MARK: - Output size budget
//
// Claude Code caps a tool result at 25k tokens by default (warning at 10k).
// Every row / article body is sent twice (markdown + structuredContent), so check
// the encoded result at the maximum limits stays under a budget, using a
// conservative ~4 chars per token.

@Suite struct `Output size budget` {
    static let budgetChars = 80_000  // ≈ 20k tokens, headroom under the 25k cap

    private func encodedSize(_ result: CallTool.Result) throws -> Int {
        try JSONEncoder().encode(result).count
    }

    @Test(arguments: ["list_starred_articles", "list_recent_articles", "search_articles"])
    func `list tools at the maximum limit stay under budget`(tool: String) throws {
        try withFixture { fixture, db in
            try fixture.addLargeArticles(count: ToolHandlers.maxLimit + 20)
            var args: [String: Value] = ["account": "OnMyMac", "limit": .int(10_000)]
            if tool == "search_articles" { args["query"] = "headline" }
            let result = ToolHandlers.handleCall(name: tool, arguments: args, database: db)
            #expect(result.isError != true)
            guard case .object(let obj)? = result.structuredContent,
                  case .array(let rows)? = obj["articles"] else {
                Issue.record("expected articles array"); return
            }
            #expect(rows.count == ToolHandlers.maxLimit)
            let size = try encodedSize(result)
            #expect(size < Self.budgetChars, "\(tool): \(size) chars")
        }
    }

    @Test func `get_article at the maximum content length stays under budget`() throws {
        try withFixture { fixture, db in
            try fixture.addLargeArticles(count: 1, bodyLength: 200_000)
            let result = ToolHandlers.handleCall(
                name: "get_article",
                arguments: ["account": "OnMyMac", "article_id": "big-0", "max_content_length": .int(10_000_000)],
                database: db
            )
            #expect(result.isError != true)
            let size = try encodedSize(result)
            #expect(size < Self.budgetChars, "get_article: \(size) chars")
        }
    }
}
