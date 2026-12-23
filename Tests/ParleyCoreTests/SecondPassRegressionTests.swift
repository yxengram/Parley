import Foundation
import Testing
@testable import ParleyCore

// Regression tests for the second full bug hunt (after 0.1.9). Each one failed before its fix, except
// aChangeDuringAListingIsKept, which guards the fix next to it.

@Suite struct SecondPassRegressionTests {
    // MARK: Files and archives

    // A file over the 4 MiB read cap can end in the middle of a character. It is still UTF-8, and
    // must not be read as GB18030, which takes nearly any run of Chinese UTF-8 bytes.
    @Test(arguments: [0, 1, 2])
    func aUTF8FileCutAtTheReadCapStaysUTF8(offset: Int) throws {
        let scratch = try MCPScratch()
        var data = Data(String(repeating: "x", count: offset).utf8)
        data.append(Data(String(repeating: "中文", count: 800_000).utf8))
        try data.write(to: scratch.url.appendingPathComponent("long.txt"))
        let text = try BuiltInFiles(rootPath: scratch.url.path)
            .read(path: "long.txt", startLine: 1, maxCharacters: 2_000, cancel: BuiltInCancelFlag())
        #expect(text.hasPrefix(String(repeating: "x", count: offset) + "中文中文"))
        #expect(!text.contains("涓"), "UTF-8 read as GB18030")
    }

    // Windows' own zip tool writes names in the system code page and leaves the UTF-8 flag off.
    @Test func zipNamesInGBKAreReadAsGBK() throws {
        let first = "技能/说明.md", second = "技能/示例.md"
        let zip = Self.storedZip([(Self.gbk(first), Data("a".utf8)), (Self.gbk(second), Data("b".utf8))])
        #expect(try SkillZip.entries(of: zip).map { $0.path.joined(separator: "/") } == [first, second])
        // Names that are UTF-8 stay so, flag or no flag.
        let utf8 = Self.storedZip([(Data(first.utf8), Data("a".utf8))])
        #expect(try SkillZip.entries(of: utf8).map { $0.path.joined(separator: "/") } == [first])
    }

    // The second byte of a GBK character can be 0x5C, a backslash: it is not a folder separator.
    @Test func aBackslashByteInsideAGBKCharacterIsNoSeparator() throws {
        let name = "誠.md"  // 0xD5 0x5C in GBK
        #expect(Self.gbk(name).contains(0x5C))
        let zip = Self.storedZip([(Self.gbk(name), Data("a".utf8))])
        #expect(try SkillZip.entries(of: zip).map(\.path) == [[name]])
        // Decoding must not open a way out either.
        let escape = Self.storedZip([(Self.gbk("..\\说明.md"), Data("a".utf8))])
        #expect(throws: SkillImportError.self) { try SkillZip.entries(of: escape) }
    }

    // MARK: Streaming

    // An event stream labelled application/json, with CRLF line ends ("\r\n" is one Character).
    @Test(arguments: ["\n", "\r\n", "\r"])
    func aMislabelledEventStreamIsReadWithAnyLineEnd(newline: String) async throws {
        let web = try LoopbackWeb()
        let lines = [#"data: {"choices":[{"delta":{"content":"Hel"}}]}"#, "",
                     #"data: {"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}"#, "", "data: [DONE]", ""]
        web.route("/v1/chat/completions", type: "application/json", lines.joined(separator: newline) + newline)
        let client = try ChatClient(baseURL: web.origin + "/v1", apiKey: nil)
        var text = ""
        for try await delta in client.streamChat(messages: [Message(role: .user, content: "hi")],
                                                 options: ChatRequestOptions(model: "m")) {
            text += delta.content ?? ""
        }
        #expect(text == "Hello")
    }

    // MARK: Context sizes

    // A server can report any number. None of these sums may trap.
    @Test func hugeReportedSizesDoNotOverflow() {
        let huge = ContextLimit(tokens: .max, source: .server)
        #expect(ContextBudget.toolResultBudget(configured: 32_000, limit: huge, used: 0) == 32_000)
        let result = ToolCallResult(status: .completed, text: "fine")
        #expect(ContextBudget.fitToolResult(result, limit: huge, used: -5).text == "fine")
        var message = Message(role: .assistant, content: "x")
        message.usage = TokenUsage(promptTokens: .max, completionTokens: .max, totalTokens: nil)
        #expect(ContextBudget.usage(messages: [message], systemPrompt: "").tokens > 0)
    }

    // The same for the reply that is streaming, and for a count read from a conversation file.
    @Test func hugeLiveCountsDoNotOverflow() {
        var message = Message(role: .assistant, content: "x")
        message.usage = TokenUsage(promptTokens: 10, completionTokens: 5, totalTokens: 15)
        message.toolDefinitionTokens = .min
        let usage = ContextBudget.usage(messages: [message], systemPrompt: "", liveCompletionTokens: .max, toolDefinitionTokens: 100)
        #expect(usage.tokens > 0)
        // What ConversationSession adds up while a reply streams.
        let live = ContextUsage(tokens: .max, isEstimated: false)
        #expect(ContextUsage(tokens: usage.tokens + live.tokens, isEstimated: false).tokens > 0)
    }

    // The second summary request carries the first summary, which can be as long as it is allowed
    // to be: the pieces leave room for it.
    @Test func everySummaryRequestFitsTheContext() {
        let messages = (0..<30).flatMap { i in
            [Message(role: .user, content: String(repeating: "word ", count: 400)),
             Message(role: .assistant, content: String(repeating: "text\(i % 10) ", count: 400))]
        }
        for limit in [8_192, 16_384] {
            let pieces = Compaction.pieces(messages, previousSummary: nil, limitTokens: limit)
            #expect(pieces.count > 1)
            #expect(pieces.flatMap { $0 }.map(\.id) == messages.map(\.id))
            let summary = String(repeating: "abcd", count: Compaction.summaryMaxTokens)
            for (i, piece) in pieces.enumerated() {
                let request = Compaction.requestMessages(previousSummary: i == 0 ? nil : summary, messages: piece)
                let input = request.reduce(0) { $0 + ContextBudget.estimateTokens(message: $1) }
                #expect(input + Compaction.summaryMaxTokens <= limit)
            }
        }
        // One request is enough, or the size is unknown: nothing is split.
        #expect(Compaction.pieces(Array(messages.prefix(2)), previousSummary: nil, limitTokens: 32_768).count == 1)
        #expect(Compaction.pieces(messages, previousSummary: nil, limitTokens: nil).count == 1)
    }

    // MARK: MCP

    // tools/list_changed, then a listing that fails: the old list is still the stale one.
    @Test func aFailedListingLeavesTheToolsStale() async throws {
        let transport = ScriptedTransport()
        let client = MCPClient(transport: transport, clientVersion: "t", startupTimeout: 5)
        try await client.connect()
        _ = try await client.listTools()
        #expect(!client.toolsAreStale)

        transport.onInbound?(.notification(method: "notifications/tools/list_changed", params: nil))
        #expect(client.toolsAreStale)
        transport.failsLists = true
        await #expect(throws: (any Error).self) { try await client.listTools() }
        #expect(client.toolsAreStale)

        transport.failsLists = false
        _ = try await client.listTools()
        #expect(!client.toolsAreStale)
    }

    // A change announced while the list is being read makes that list stale already.
    @Test func aChangeDuringAListingIsKept() async throws {
        let transport = ScriptedTransport()
        let client = MCPClient(transport: transport, clientVersion: "t", startupTimeout: 5)
        try await client.connect()
        transport.announcesDuringList = true
        _ = try await client.listTools()
        #expect(client.toolsAreStale)
    }

    // A crash message often ends without a newline: it is the line that says what went wrong.
    @Test func theLastStderrLineIsKeptWithoutANewline() async throws {
        let log = MCPLogBuffer()
        let exited = MCPFlag()
        let process = try MCPStdioProcess(
            executable: "/bin/sh", args: ["-c", "echo first >&2; printf 'fatal: no config' >&2"], environment: [:],
            cwd: "/", log: log, onLine: { _ in }, onExit: { _ in exited.set() },
            onOversizedLine: {})
        #expect(await eventually { log.snapshot().count == 2 })
        #expect(log.snapshot() == ["first", "fatal: no config"])
        _ = process
    }

    // MARK: Helpers

    private static func gbk(_ text: String) -> Data {
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return text.data(using: encoding)!
    }

    /// A zip of stored entries whose names are given as bytes, with no flags set.
    private static func storedZip(_ items: [(name: Data, data: Data)]) -> Data {
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
        var out: [UInt8] = [], central: [UInt8] = []
        for item in items {
            let offset = UInt32(out.count), size = UInt32(item.data.count), crc = SkillZip.crc32(item.data)
            out += u32(0x0403_4B50) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0) + u32(crc)
                + u32(size) + u32(size) + u16(item.name.count) + u16(0) + [UInt8](item.name) + [UInt8](item.data)
            central += u32(0x0201_4B50) + u16(20) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0) + u32(crc)
                + u32(size) + u32(size) + u16(item.name.count) + u16(0) + u16(0) + u16(0) + u16(0) + u32(0)
                + u32(offset) + [UInt8](item.name)
        }
        let at = UInt32(out.count)
        out += central + u32(0x0605_4B50) + u16(0) + u16(0) + u16(items.count) + u16(items.count)
            + u32(UInt32(central.count)) + u32(at) + u16(0)
        return Data(out)
    }
}

/// A server with one tool, answered in memory.
private final class ScriptedTransport: MCPTransport, @unchecked Sendable {
    let isHTTP = false
    var failsLists = false
    var announcesDuringList = false
    var onInbound: (@Sendable (MCPInbound) -> Void)?
    var onClosed: (@Sendable (Error?) -> Void)?

    func start() async throws {}
    func notify(_ message: MCPOutbound) async throws {}
    func respond(to id: JSONValue, result: JSONValue?, error: MCPRPCError?, headers: [String: String]) async throws {}
    func resetSession() {}
    func close(grace: TimeInterval) async {}

    func send(_ message: MCPOutbound) async throws -> MCPResponse {
        switch message.method {
        case "initialize":
            return MCPResponse(result: .object([
                "protocolVersion": .string("2025-06-18"),
                "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
                "serverInfo": .object(["name": .string("scripted"), "version": .string("1")]),
            ]), error: nil)
        case "tools/list":
            if failsLists { throw MCPError.timedOut(seconds: 1) }
            if announcesDuringList { onInbound?(.notification(method: "notifications/tools/list_changed", params: nil)) }
            return MCPResponse(result: .object(["tools": .array([.object([
                "name": .string("one"), "inputSchema": .object(["type": .string("object")]),
            ])])]), error: nil)
        default:
            return MCPResponse(result: nil, error: MCPRPCError(code: -32601, message: "no", data: nil))
        }
    }
}
