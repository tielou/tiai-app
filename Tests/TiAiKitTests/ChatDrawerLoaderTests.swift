import Foundation
import Testing

@testable import TiAiKit

/// The drawer's load, tested without a view.
///
/// What is under test is not the decoding — `ContractTests` covers the routes
/// and the row model — it is the degradation: what the user sees when one of
/// the two requests does not answer. That is the part a later "simplification"
/// is most likely to break, because the wrong behaviour (one request's failure
/// blanking the whole drawer, or an empty pinned list overwriting the cached
/// one) still looks fine on a healthy server.
struct ChatDrawerLoaderTests {
    private let chatsKey = "chats@test"
    private let pinnedKey = "chatsPinned@test"

    /// Answers the drawer's two endpoints independently so a test can break one
    /// of them. `/chats/list` is the one the screen cannot render without;
    /// `/chats/pinned` is the optional one.
    ///
    /// `@unchecked Sendable` is safe here only because one task touches it at a
    /// time: the test sets the behaviours before starting the load and reads the
    /// counters back after it finishes.
    private final class DrawerTransport: APITransport, @unchecked Sendable {
        enum Behaviour {
            case ok(String)
            /// Any 4xx — not transient, so the retry ladder is skipped and the
            /// test does not sleep through it.
            case status(Int)
            /// Longer than any deadline used here; only cancellation ends it.
            case hangs
            /// Answers, but only after `delay` — long enough to lose a shorter
            /// deadline, short enough to win a longer one.
            case slow(TimeInterval, String)
        }

        var list: Behaviour = .ok("chats-list.json")
        var pinned: Behaviour = .ok("chats-pinned.json")
        /// Counts the requests that ended because somebody cancelled them.
        /// An actor rather than a `var` because this one really is written from
        /// the request's task while the test reads it from its own.
        let cancellations = CancelLog()

        private func http(_ code: Int, for request: URLRequest) -> HTTPURLResponse {
            HTTPURLResponse(
                url: request.url!, statusCode: code,
                httpVersion: "HTTP/1.1", headerFields: nil)!
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let behaviour =
                (request.url?.path.hasSuffix("/chats/pinned") ?? false) ? pinned : list
            switch behaviour {
            case let .ok(fixture):
                return (Fixture.data(fixture), http(200, for: request))
            case let .slow(delay, fixture):
                try await Task.sleep(for: .seconds(delay))
                return (Fixture.data(fixture), http(200, for: request))
            case let .status(code):
                return (Data(#"{"detail":"no"}"#.utf8), http(code, for: request))
            case .hangs:
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    // The request is gone because somebody cancelled it, not
                    // because it answered — that is the whole assertion below.
                    await cancellations.note()
                    throw error
                }
                return (Fixture.data("chats-pinned.json"), http(200, for: request))
            }
        }

        func bytes(_ request: URLRequest) async throws -> (ByteStream, HTTPURLResponse) {
            let (data, response) = try await send(request)
            let http = try #require(response as? HTTPURLResponse)
            return (
                ByteStream { AsyncThrowingStream { $0.yield(data); $0.finish() } }, http
            )
        }
    }

    /// The loader's cache as a dictionary that remembers every write, so "the
    /// pinned cache was not poisoned" is an assertion rather than a race.
    ///
    /// `@unchecked Sendable` is safe here only because one task touches it at a
    /// time: the load under test is a single task and the test reads the state
    /// back after it returns.
    private final class MemoryCache: ChatDrawerCache, @unchecked Sendable {
        private var store: [String: Data] = [:]
        private(set) var writes: [String] = []

        func seed(_ rows: [ChatSummary], key: String) {
            store[key] = try! JSONEncoder().encode(rows)
        }

        func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
            store[key].flatMap { try? JSONDecoder().decode(type, from: $0) }
        }

        func save<T: Encodable & Sendable>(_ value: T, key: String) {
            writes.append(key)
            store[key] = (try? JSONEncoder().encode(value)) ?? Data()
        }
    }

    /// Counts cancellations across tasks. An actor because the write happens on
    /// the cancelled request's task and the read on the test's — the two fakes
    /// above get away with `@unchecked Sendable` only because a single task
    /// touches them.
    private actor CancelLog {
        private(set) var count = 0
        func note() { count += 1 }
    }

    private func client(_ transport: DrawerTransport) -> OWUIClient {
        OWUIClient(
            server: Server(baseURL: URL(string: "https://chat.example.co")!, token: "tok"),
            transport: transport)
    }

    private func load(
        _ transport: DrawerTransport, cache: MemoryCache,
        deadline: TimeInterval? = 0.5
    ) async throws -> ChatListSections {
        try await ChatDrawerLoader.load(
            client: client(transport), chatsKey: chatsKey, pinnedKey: pinnedKey,
            cache: cache, pinnedDeadline: deadline)
    }

    /// The happy path, and the reason there are two requests at all: the recents
    /// come from `/chats/list` and the pins come from `/chats/pinned`, because
    /// the list response cannot name its pinned rows.
    @Test func bothGroupsComeFromTheirOwnEndpoint() async throws {
        let cache = MemoryCache()
        let sections = try await load(DrawerTransport(), cache: cache)

        #expect(!sections.pinned.isEmpty)
        #expect(!sections.recents.isEmpty)
        // Both groups were written through, which is what a cold launch reads.
        #expect(cache.writes.contains(chatsKey))
        #expect(cache.writes.contains(pinnedKey))
    }

    /// The degradation that matters: an instance without the route, or one bad
    /// trip through the retry ladder, must not blank the list the user came
    /// for, and must not overwrite the pins already on disk with nothing.
    @Test func aFailedPinnedFetchStillShowsTheRecentsAndKeepsTheCachedPins() async throws {
        let transport = DrawerTransport()
        transport.pinned = .status(404)
        let cache = MemoryCache()
        let cached = try Fixture.decode([ChatSummary].self, "chats-pinned.json")
        cache.seed(cached, key: pinnedKey)

        let sections = try await load(transport, cache: cache)

        let list = try Fixture.decode([ChatSummary].self, "chats-list.json")
        #expect(sections.recents.map(\.id) == list.map(\.id))
        // The pins come off the disk for this pass, so the section does not
        // blink out on a transient failure.
        #expect(sections.pinned.map(\.id) == cached.map(\.id))
        // The point of the whole branch: nothing was written over the pins.
        #expect(!cache.writes.contains(pinnedKey))
        #expect(cache.writes.contains(chatsKey))
    }

    /// The trap, pinned down so it is a known trade rather than an accident.
    /// With nothing on disk, a chat that is pinned server-side is in neither
    /// group — `/chats/list` excludes it and this group is empty — so it is
    /// absent from the drawer until the next refresh answers. That is the price
    /// of not using `include_pinned`, and it self-heals; see the comment on the
    /// fallback in `ChatDrawerLoader`.
    @Test func aFailedPinnedFetchWithNothingCachedOmitsThePinnedChat() async throws {
        let transport = DrawerTransport()
        transport.pinned = .status(404)

        let sections = try await load(transport, cache: MemoryCache())
        let pinned = try Fixture.decode([ChatSummary].self, "chats-pinned.json")

        #expect(sections.pinned.isEmpty)
        #expect(!sections.recents.isEmpty)
        // And the pinned chat is in neither group, so there is no row for it.
        let ids = Set(sections.pinned.map(\.id) + sections.recents.map(\.id))
        #expect(ids.isDisjoint(with: pinned.map(\.id)))
    }

    /// A `/chats/pinned` that never answers must not gate a list that did. The
    /// ceiling is on the wait rather than on the request, because a GET that
    /// fails transiently rides the whole retry ladder first.
    @Test func aHangingPinnedCallDoesNotGateTheDrawer() async throws {
        let transport = DrawerTransport()
        transport.pinned = .hangs
        let list = try Fixture.decode([ChatSummary].self, "chats-list.json")

        let started = ContinuousClock.now
        let sections = try await load(transport, cache: MemoryCache(), deadline: 0.2)

        #expect(sections.recents.map(\.id) == list.map(\.id))
        #expect(sections.pinned.isEmpty)
        // The load returned on the deadline, not on the request's 60 s.
        #expect(started.duration(to: .now) < .seconds(2))
    }

    /// The win side of the deadline, not just the loss side: a `/chats/pinned`
    /// that is slow but answers inside the ceiling still gets through, so the
    /// ceiling trims hangs rather than discarding a working section on a slow
    /// server. 0.4 s under a 0.5 s deadline is deliberately tight: a wait that
    /// gave up early, or an answer dropped after it arrived, would fail here.
    @Test func aSlowPinnedFetchThatBeatsTheDeadlineStillWins() async throws {
        let transport = DrawerTransport()
        transport.pinned = .slow(0.4, "chats-pinned.json")
        let cache = MemoryCache()
        let pinned = try Fixture.decode([ChatSummary].self, "chats-pinned.json")

        let sections = try await load(transport, cache: cache, deadline: 0.5)

        #expect(sections.pinned.map(\.id) == pinned.map(\.id))
        // And it was kept, which is what the next slow refresh falls back to.
        #expect(cache.writes.contains(pinnedKey))
    }

    /// End to end on the production choice of deadline (`deadline: nil`): a cold
    /// drawer with a slow-but-working `/chats/pinned` still gets its pins rather
    /// than an empty group off an empty cache. The warm/cold choice itself is
    /// pinned by the two tests below — a timing test that separated 6 s from 25 s
    /// would have to run for 6 s, so the rule is tested as a function instead of
    /// as a stopwatch.
    @Test func aColdPinnedCacheStillLetsASlowPinnedFetchAnswer() async throws {
        let transport = DrawerTransport()
        transport.pinned = .slow(0.4, "chats-pinned.json")

        let sections = try await load(transport, cache: MemoryCache(), deadline: nil)

        #expect(!sections.pinned.isEmpty)
    }

    /// The rule behind the two numbers: the short ceiling is only affordable
    /// where losing the race defers the update, and the long one is only paid
    /// where losing it loses the chats.
    @Test func theDeadlineIsChosenByWhetherThereIsAnythingToFallBackTo() throws {
        let pin = try Fixture.decode([ChatSummary].self, "chats-pinned.json")

        // Nothing on disk, and an empty list on disk, are the same case: there
        // is nothing to fall back to.
        #expect(ChatDrawerLoader.pinnedDeadline(cachedPins: nil)
                == ChatDrawerLoader.coldPinnedDeadline)
        #expect(ChatDrawerLoader.pinnedDeadline(cachedPins: [])
                == ChatDrawerLoader.coldPinnedDeadline)
        #expect(ChatDrawerLoader.pinnedDeadline(cachedPins: pin)
                == ChatDrawerLoader.defaultPinnedDeadline)
    }

    /// And the two values are chosen against the ladder they have to coexist
    /// with: the cold one has to leave room for the whole backoff sum (or a
    /// booting server still loses its pins), the warm one has to stay well under
    /// it (or the drawer is held for the better part of a minute for a section
    /// that is usually empty).
    @Test func theColdDeadlineCoversTheRetryLadder() {
        // The backoff between attempts; the per-attempt timeouts are on top of
        // this, which is why a hang is still cut off rather than waited out.
        let backoff = OWUIClient.retryDelays.reduce(0, +)
        #expect(ChatDrawerLoader.coldPinnedDeadline >= backoff)
        #expect(ChatDrawerLoader.defaultPinnedDeadline < backoff)
    }

    /// The drawer closing cancels the load, and the pinned request has to go
    /// with it. It is an unstructured task, so it does not inherit the caller's
    /// cancellation: without the handler the request sits out its deadline — 60 s
    /// here — holding a socket while the user reopens the drawer behind it.
    @Test func cancellingTheLoadCancelsThePinnedRequest() async throws {
        let transport = DrawerTransport()
        transport.pinned = .hangs
        let task = Task {
            try await load(transport, cache: MemoryCache(), deadline: 60)
        }
        // Let the pinned request get properly into flight, then close the drawer.
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()

        let started = ContinuousClock.now
        // The result is not the point; the load is allowed to come back with
        // whatever it has, or with nothing at all.
        _ = try? await task.value
        #expect(started.duration(to: .now) < .seconds(2), "back on cancellation, not on the deadline")
        // And the request itself saw it, not merely the await on it.
        let seen = await transport.cancellations.count
        #expect(seen == 1)
    }

    /// And the other direction: when the list fails, that error is what the
    /// screen needs — a 401 is a sign-out, and it must not arrive behind a
    /// pinned call nobody is going to read.
    @Test func aFailedChatListIsTheErrorAndDoesNotWaitForThePinnedCall() async throws {
        let transport = DrawerTransport()
        transport.list = .status(401)
        transport.pinned = .hangs

        let started = ContinuousClock.now
        await #expect(throws: APIError.unauthorized) {
            try await load(transport, cache: MemoryCache(), deadline: 60)
        }
        // Cancelled with the load, not waited out: the deadline here is a
        // minute, so a joined (rather than cancelled) child would trip this.
        #expect(started.duration(to: .now) < .seconds(2))
    }
}
