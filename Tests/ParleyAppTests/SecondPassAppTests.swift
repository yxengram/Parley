import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Parley
@testable import ParleyCore

// Regression tests for the second full bug hunt (after 0.1.9). Each one failed before its fix, except
// theParserMatchesTheSharedVectors (it ties the parser to the web port's vectors),
// aProviderFieldFollowsItsProvider (it covers a helper that is new) and aProviderWithoutAKeyIsDeleted.

@Suite struct SecondPassPresentationTests {
    // The web pages' parser is a port of this one, and both read the same vectors.
    @Test func theParserMatchesTheSharedVectors() throws {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("tools/reader-tests/parse-cases.json"))
        let cases = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(cases.count >= 31)
        for item in cases {
            let input = try #require(item["input"] as? String)
            let blocks = MarkdownParser.parse(input).map(Self.json)
            #expect(blocks as NSArray == item["blocks"] as? NSArray, "\(input.debugDescription)")
        }
    }

    private static func json(_ block: MarkdownBlock) -> [String: Any] {
        switch block {
        case .paragraph(let text): return ["type": "paragraph", "text": text]
        case .heading(let level, let text): return ["type": "heading", "level": level, "text": text]
        case .code(let language, let code): return ["type": "code", "language": language, "code": code]
        case .quote(let text): return ["type": "quote", "text": text]
        case .rule: return ["type": "rule"]
        case .list(let items):
            return ["type": "list", "items": items.map { ["indent": $0.indent, "marker": $0.marker, "text": $0.text] as [String: Any] }]
        }
    }

    // CommonMark: a backtick fence's info string holds no backtick, so this line is inline code.
    @Test func aLineOfInlineCodeInThreeBackticksOpensNoFence() {
        let blocks = MarkdownParser.parse("```print(1)```\n\nAfter **that**.")
        #expect(blocks.map(Self.json) as NSArray == [
            ["type": "paragraph", "text": "```print(1)```"], ["type": "paragraph", "text": "After **that**."],
        ] as NSArray)
        // A tilde fence may name anything.
        #expect(MarkdownParser.parse("~~~a`b\nx\n~~~").map(Self.json) as NSArray == [["type": "code", "language": "a`b", "code": "x"]] as NSArray)
    }

    @Test(arguments: ["\r\n", "\r"])
    func otherLineEndsAreLineEnds(newline: String) {
        let lines = ["# Title", "- one", "- two", "", "```sh", "ls", "```", "After"]
        #expect(MarkdownParser.parse(lines.joined(separator: newline)).map(Self.json) as NSArray
                == MarkdownParser.parse(lines.joined(separator: "\n")).map(Self.json) as NSArray)
    }

    // 59.6 s is a minute, not "60 s".
    @Test func durationsRoundOnceBeforeTheyAreSplit() {
        #expect(ThinkingDisclosure.format(59.4) == ThinkingDisclosure.format(59))
        #expect(ThinkingDisclosure.format(59.6) == ThinkingDisclosure.format(60))
        #expect(!ThinkingDisclosure.format(59.6).contains("60"))
    }

    // An imported argument can hold a newline or be empty. Renaming the server must not change what it runs.
    @Test func argumentsTheEditorCannotShowSurviveAnUnrelatedSave() {
        let config = MCPServerConfig(name: "Script", command: "python3")
        let secrets = MCPServerSecrets(args: ["-c", "import sys\nprint(1)", ""], env: [:])
        var draft = MCPServerDraft(config: config, secrets: secrets)
        draft.name = "Renamed"
        #expect(draft.applied(to: config).secrets.args == secrets.args)
        // An edit of the field is what the field says.
        draft.arguments = "-c\nprint(2)\n"
        #expect(draft.applied(to: config).secrets.args == ["-c", "print(2)"])
    }

    // More pictures than fit in a line go on in the next one, inside the column.
    @MainActor
    @Test func manyAttachmentsWrap() {
        let pictures = (0..<10).map { Attachment(kind: .image, filename: "\($0).png", mimeType: "image/png", data: Data()) }
        func size(_ count: Int) -> CGSize {
            NSHostingController(rootView: AttachmentStrip(attachments: Array(pictures.prefix(count)), alignment: .trailing))
                .sizeThatFits(in: CGSize(width: 600, height: 10_000))
        }
        #expect(size(10).width <= 600)
        #expect(size(10).height > size(2).height * 2)
        #expect(size(2).height < 200)
    }

    // Text that wraps differently after the window is resized needs another height.
    @MainActor
    @Test func theComposerFollowsItsWidth() async throws {
        final class Box { var height: CGFloat = 0 }
        let box = Box()
        let text = String(repeating: "several words that wrap ", count: 12)
        let view = ComposerTextView(text: .constant(text), height: Binding(get: { box.height }, set: { box.height = $0 }),
                                    focusToken: 0, onSubmit: {}, onPasteFiles: { _ in }, onPasteImageData: { _ in })
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 200), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(await waitUntil { box.height > 0 })
        let wide = box.height
        window.setContentSize(NSSize(width: 260, height: 200))
        host.layoutSubtreeIfNeeded()
        #expect(await waitUntil(timeout: 2) { box.height > wide + 20 }, "stayed at \(box.height)")
        window.close()
    }
}

@Suite(.serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: python3Path)))
@MainActor
struct SecondPassAppTests {
    // After an image refusal, a probe that learns nothing (the server is down) must not replace
    // what is known with "refuses images" and nothing else.
    @Test func anEmptyProbeKeepsWhatIsKnown() async throws {
        let server = try await startMockServer(flavor: "strata-share")
        let fx = try Fixture(baseURL: server.baseURL, defaultModel: "strata-novision")
        defer { fx.cleanup() }
        fx.state.followsReplyEnd = true
        await fx.state.refreshContextInfo(provider: fx.provider, model: "strata-novision")
        let session = try await fx.create()
        let image = Attachment(kind: .image, filename: "a.png", mimeType: "image/png", data: Data([0x89, 0x50]))
        session.send(text: "look", attachments: [image], settings: fx.settings)
        try await fx.waitForReply(session)
        let known = try #require(fx.state.contextInfo(provider: fx.provider, model: "strata-novision"))
        #expect(known.acceptsImages == false && known.serverKind == .strata)

        await server.stop()
        await fx.state.refreshContextInfo(provider: fx.provider, model: "strata-novision", force: true)
        #expect(fx.state.contextInfo(provider: fx.provider, model: "strata-novision") == known)
    }

    // The base URL changed while the old server's list was loading: the list shown is the new server's.
    @Test func aModelListFromTheOldAddressIsDropped() async throws {
        try await withFixture { fx in
            let (slow, port) = try Self.silentListener()
            var old = fx.provider
            old.baseURL = "http://127.0.0.1:\(port)/v1"
            fx.settings.providers = [old]
            let first = Task { await fx.state.refreshModels(for: old) }
            #expect(await waitUntil { fx.state.modelLoadState[old.id] == .loading })

            fx.settings.providers = [fx.provider]
            await fx.state.loadModelsIfNeeded(for: fx.provider)
            #expect(fx.state.modelLoadState[old.id] == .loaded)
            let models = fx.state.modelsByProvider[old.id]
            #expect(models?.isEmpty == false)

            // The old request ends (its connection is dropped) after the new one: nothing changes.
            let client = accept(slow, nil, nil)
            close(client)
            close(slow)  // URLSession tries a dropped GET once more
            await first.value
            #expect(fx.state.modelLoadState[old.id] == .loaded)
            #expect(fx.state.modelsByProvider[old.id] == models)
            #expect(fx.state.modelFetchError == nil)
        }
    }

    // A chat that closes while the list loads takes only its own wait with it.
    @Test func closingAChatDoesNotFailTheModelList() async throws {
        try await withFixture { fx in
            let (slow, port) = try Self.silentListener()
            var provider = fx.provider
            provider.baseURL = "http://127.0.0.1:\(port)/v1"
            fx.settings.providers = [provider]
            let chat = Task { await fx.state.loadModelsIfNeeded(for: provider) }
            #expect(await waitUntil { fx.state.modelLoadState[provider.id] == .loading })
            chat.cancel()
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(fx.state.modelLoadState[provider.id] == .loading)
            close(slow)
            #expect(await waitUntil { fx.state.modelLoadState[provider.id] != .loading })
        }
    }

    // No key in the Keychain is no reason to keep a local server's provider.
    @Test func aProviderWithoutAKeyIsDeleted() async throws {
        try await withFixture { fx in
            try fx.state.deleteProvider(fx.provider.id)
            #expect(fx.settings.providers.isEmpty)
            #expect(fx.settings.defaultProviderID == nil)
        }
    }

    // A provider's text field may write once more after a deletion changed the order.
    @Test func aProviderFieldFollowsItsProvider() async throws {
        try await withFixture { fx in
            let a = Provider(name: "A", baseURL: "http://a/v1"), b = Provider(name: "B", baseURL: "http://b/v1")
            fx.settings.providers = [a, b]
            let name = ProviderEditor.field(\.name, of: a.id, in: fx.settings)
            fx.settings.providers = [b]
            name.wrappedValue = "typed late"
            #expect(fx.settings.providers.map(\.name) == ["B"])
            #expect(name.wrappedValue == "")
        }
    }

    // Test Connection in Settings answers for the provider as it was when the button was pressed.
    @Test func aTestedListForAnOldAddressIsNotStored() async throws {
        try await withFixture { fx in
            var old = fx.provider
            old.baseURL = "http://127.0.0.1:9/v1"
            fx.state.storeModels(["old-model"], for: old)
            #expect(fx.state.modelsByProvider[fx.provider.id] == nil)
            fx.settings.providers = []
            fx.state.storeModels(["late"], for: fx.provider)
            #expect(fx.state.modelsByProvider[fx.provider.id] == nil)
        }
    }

    // A failed move to the Trash keeps the conversation, with the change that was about to be saved.
    @Test func aFailedMoveToTheTrashKeepsPendingChanges() async throws {
        try await withFixture { fx in
            let session = try await fx.create()
            try await fx.send("hello", in: session)
            let entry = try #require(fx.state.entry(id: session.id))
            session.conversation.settings.systemPrompt = "typed just now"
            session.settingsChanged(debounced: true)
            fx.state.trashItem = { _ in throw CocoaError(.fileWriteNoPermission) }
            fx.state.moveToTrash(entry)
            #expect(fx.state.notice != nil)
            #expect(try readPlain(session.fileURL).settings.systemPrompt == "typed just now")
        }
    }

    private static func silentListener() throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard fd >= 0, bound, listen(fd, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }
}
