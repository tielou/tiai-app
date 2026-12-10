import Foundation
import Testing

@testable import TiAiKit

/// Round trips through the exact codecs `DiskCache` uses.
///
/// The bug these tests exist for is invisible to the rest of the suite: several
/// models hand-write `init(from:)` against a keys enum named `Keys`, and Swift's
/// `Codable` synthesis only honours one named `CodingKeys` — so the *encode*
/// side wrote Swift property names with the default `Date` strategy (seconds
/// since 2001), which nobody's decoder reads back. Nothing threw; every cached
/// timestamp came back as 1970 and every drawer row read "76w".
///
/// Which is why almost every assertion here is whole-value `decoded == original`.
/// Field-by-field checks (`messages.count`, ids, "not epoch") all pass while
/// nested fields are silently nil — a wrong implementation sails through them and
/// a wrong *fix* looks like a fixed one.
///
/// `ChatDrawerLoaderTests` seeds and asserts ids, not dates — its `MemoryCache`
/// fake uses the same plain codecs as `DiskCache`, so date survival is checked
/// only here.
struct CacheRoundTripTests {
    /// Encode then decode with the same plain coder pair `DiskCache` uses.
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// Wire-shaped message: the keys are the server's, the timestamp is unix
    /// seconds, and every field the decoder reads is populated so a loss on the
    /// encode side shows up as an inequality.
    private let messageJSON = """
        {
          "id": "assistant-2",
          "role": "assistant",
          "content": "Because the KV pool was full.",
          "parentId": "user-1",
          "childrenIds": ["assistant-3"],
          "model": "local-personal",
          "done": true,
          "timestamp": 1760000100,
          "sources": [{ "type": "web", "title": "KV cache", "url": "https://example.co/kv" }],
          "files": [{ "id": "f1", "name": "plan.pdf", "file": { "meta": { "content_type": "application/pdf" } } }],
          "embeds": [{ "url": "https://example.co/x" }],
          "statusHistory": [
            { "status": "thinking", "done": true, "created_at": 1760000090 },
            { "status": "calling tool: homelab", "done": true }
          ],
          "usage": {
            "prompt_tokens": 4210, "completion_tokens": 88, "total_tokens": 4298,
            "completion_tokens_per_second": 12.5
          },
          "meta": { "tags": ["homelab"] },
          "output": [{ "type": "function_call", "name": "search" }]
        }
        """

    // MARK: - the reported bug

    /// AC1, AC3: a cached chat list comes back with the dates it went in with.
    @Test func chatSummaryDatesSurviveRoundTrip() throws {
        let summaries: [ChatSummary] = try Fixture.decode([ChatSummary].self, "chats-list.json")
        // The fixture is the guard: row 0 carries all three dates, so a round
        // trip that drops one has something to drop.
        #expect(summaries[0].lastReadAt != nil)
        #expect(summaries[0].updatedAt > Date(timeIntervalSince1970: 1_577_836_800))

        #expect(try roundTrip(summaries) == summaries)
    }

    /// AC2: the same for a message — including `parentId`/`childrenIds`, whose
    /// loss flattened every cached transcript, and `statusHistory.created_at`.
    @Test func chatMessageSurvivesRoundTrip() throws {
        let message = try decode(ChatMessage.self, messageJSON)
        // One targeted assertion for a readable failure: the tree walk needs
        // these and the synthesised encode wrote `parentID`/`childrenIDs`.
        #expect(message.parentID == "user-1")
        #expect(message.childrenIDs == ["assistant-3"])

        #expect(try roundTrip(message) == message)
    }

    /// `done` absent means "still being written", which is not the same as the
    /// `done == true` rendering default — so the tri-state has to survive too.
    @Test func chatMessageDoneFlagStaysNilWhenAbsent() throws {
        let message = try decode(
            ChatMessage.self,
            """
            {"id": "a9", "role": "assistant", "content": "half an", "timestamp": 1760000100}
            """)
        #expect(message.doneFlag == nil)
        #expect(message.done)

        let decoded = try roundTrip(message)
        #expect(decoded == message)
        #expect(decoded.doneFlag == nil)
    }

    /// The cached-chat path (`chat-<id>`): a `ChatDetail` round trip is the load-
    /// bearing one, because it fails if `TokenUsage`, the `chat.history` nesting,
    /// or any single nested field is wrong. Before the fix a cached detail came
    /// back with zero messages and no `currentID`.
    @Test func chatDetailSurvivesRoundTrip() throws {
        let detail = try Fixture.decode(ChatDetail.self, "chat-detail.json")
        // Guard the fixture rather than the fix: three messages, a branch, and a
        // usage record with numbers in it.
        #expect(detail.messages.count == 3)
        #expect(detail.currentID == "assistant-2")
        #expect(detail.thread.last?.usage?.promptTokens == 4210)

        #expect(try roundTrip(detail) == detail)
    }

    /// AC2, the failure class of #61 in miniature: `TokenUsage` is nested inside
    /// `ChatMessage`, has the same key mismatch, and decodes-and-forgets — so
    /// without an encode side every cached transcript silently returns an
    /// all-nil usage instead of failing.
    @Test func tokenUsageSurvivesRoundTrip() throws {
        let message = try decode(ChatMessage.self, messageJSON)
        #expect(message.usage?.totalTokens == 4298)

        let decoded = try roundTrip(message)
        #expect(decoded.usage?.promptTokens == 4210)
        #expect(decoded.usage?.completionTokensPerSecond == 12.5)
        #expect(decoded == message)
    }

    /// AC2 for `Note`. Its encode was already hand-written with the right keys,
    /// so the value was the bug: a reference-date Double is a *plausible* number
    /// for `Note`'s magnitude-inference decoder (~31 years early, not epoch),
    /// which is why "not epoch" would pass here and why the magnitude is asserted
    /// outright. `writeAccess` was simply never written, so a read-only note came
    /// back editable.
    @Test func noteRoundTripsExactlyIncludingWriteAccess() throws {
        let note = Note(
            id: "n1",
            title: "Kos — 7 Days",
            data: .object(["content": .object(["md": .string("# Kos\nbody line")])]),
            isPinned: true,
            writeAccess: false,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_100),
            createdAt: Date(timeIntervalSince1970: 1_760_000_000)
        )

        let data = try JSONEncoder().encode(note)
        let wire = try JSONDecoder().decode([String: JSONValue].self, from: data)
        guard case let .number(stamp)? = wire["updated_at"] else {
            Issue.record("updated_at must be a number, got \(String(describing: wire["updated_at"]))")
            return
        }
        #expect(stamp < 1e11, "reference-date seconds (\(stamp)) would read back as ~1972")

        let decoded = try roundTrip(note)
        #expect(decoded.writeAccess == false)
        #expect(decoded == note)
    }

    // MARK: - what must not change

    /// AC4: caches written by the buggy build still decode. They decode to epoch
    /// dates — that is the tolerated loss — but they must not *throw*, or the fix
    /// turns every existing cache into a miss on the way to a crash-free refresh.
    @Test func legacyBuggyCachePayloadStillDecodes() throws {
        // Verbatim shape of the synthesised encode: camelCase property names,
        // seconds since the reference date.
        let legacy = """
            {"id":"a","title":"T","updatedAt":781692800.5,"createdAt":781692800.0,
             "pinned":false,"archived":false}
            """
        let summary = try decode(ChatSummary.self, legacy)
        #expect(summary.id == "a")
        #expect(summary.updatedAt == Date(timeIntervalSince1970: 0))
        #expect(summary.createdAt == Date(timeIntervalSince1970: 0))
    }

    /// The network constraint: the same `init(from:)` serves both paths, so
    /// keeping the cache honest may not narrow what the wire can say. Unix
    /// seconds from the list endpoint, milliseconds on a message timestamp.
    @Test func networkWireFormatUnchanged() throws {
        let summaries: [ChatSummary] = try Fixture.decode([ChatSummary].self, "chats-list.json")
        #expect(summaries[0].updatedAt > Date(timeIntervalSince1970: 1_577_836_800))
        #expect(summaries[0].updatedAt == Date(timeIntervalSince1970: 1_760_000_100))

        let ms = try decode(
            ChatMessage.self,
            """
            {"id":"a1","role":"assistant","content":"hi","timestamp":1760000000000}
            """)
        #expect(ms.timestamp == Date(timeIntervalSince1970: 1_760_000_000))
    }

    // MARK: - the real cache

    /// AC3 against the real thing: the envelope, the TTL check, the file path.
    ///
    /// Delete if flaky: AC3 is satisfied by the model-level round trips above;
    /// this one exists to prove the real envelope + TTL path works.
    @Test func diskCacheRoundTripRealFile() async throws {
        // UUID-scoped so concurrent runs and leftover files cannot collide, and
        // so nothing here deletes another test's cache.
        let key = DiskCache.key("roundtrip-\(UUID().uuidString)", host: "test")
        let url = Self.cacheFile(for: key)
        defer { try? FileManager.default.removeItem(at: url) }

        let summaries: [ChatSummary] = try Fixture.decode([ChatSummary].self, "chats-list.json")
        DiskCache.save(summaries, key: key)

        // `save` is `Task.detached(priority: .utility)` fire-and-forget, so the
        // only honest wait is a poll on the read side.
        var loaded: [ChatSummary]?
        for _ in 0..<250 {
            if let value = DiskCache.load([ChatSummary].self, key: key) {
                loaded = value
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let decoded = try #require(loaded, "DiskCache never wrote \(url.path)")
        #expect(decoded == summaries)
    }

    /// Mirrors `DiskCache.file(for:)`, which is private: `cachesDirectory/
    /// tiai-cache/<key with slashes as underscores>.json`.
    private static func cacheFile(for key: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return dir
            .appendingPathComponent("tiai-cache")
            .appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + ".json")
    }
}
