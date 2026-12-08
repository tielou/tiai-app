import Foundation

/// The disk cache as the drawer's loader needs it: two keys, a read, a write.
///
/// A protocol rather than `DiskCache` directly so the rules below are testable,
/// and going through the real one would not work anyway: `DiskCache.save` is a
/// detached fire-and-forget write, so a test asserting "the pinned cache was
/// not poisoned" would be racing a background task.
protocol ChatDrawerCache: Sendable {
    func load<T: Decodable>(_ type: T.Type, key: String) -> T?
    func save<T: Encodable & Sendable>(_ value: T, key: String)
}

/// The production cache.
struct DiskChatDrawerCache: ChatDrawerCache {
    func load<T: Decodable>(_ type: T.Type, key: String) -> T? { DiskCache.load(type, key: key) }
    func save<T: Encodable & Sendable>(_ value: T, key: String) { DiskCache.save(value, key: key) }
}

/// The drawer's load: two requests, joined, with the rules for what happens
/// when one of them does not answer.
///
/// Out of `ChatListView.init` for two reasons. The rules are the part most
/// likely to be "simplified" later and the part a view can assert nothing about,
/// so they are testable here (`ChatDrawerLoaderTests`); and the pinned request
/// needs to be cancellable, which an `async let` in a closure is not.
enum ChatDrawerLoader {
    /// How long the drawer waits for `/chats/pinned` when the disk already has a
    /// pinned list to fall back to.
    ///
    /// The ceiling has to be on the *wait*, not on one request: a transient
    /// failure goes through the whole retry ladder (six attempts, ~17 s of
    /// backoff on top of a timeout each), so a short `timeout:` on the call
    /// would still let a bad endpoint hold the drawer for the better part of a
    /// minute.
    ///
    /// The tension, rather than a claim about healthy routes: the ladder is
    /// deliberately long (~25 s, because a self-hosted container restart takes
    /// about that long), so a `/chats/pinned` that legitimately answers in 8 s
    /// would lose this race on *every* load — the slow server the ladder exists
    /// for is exactly the one a flat 6 s punishes. What makes 6 s affordable
    /// here and nowhere else is the fallback: with pins on disk, losing the race
    /// defers the update to the next refresh instead of losing the section. See
    /// `coldPinnedDeadline` for the case where there is nothing to fall back to.
    static let defaultPinnedDeadline: TimeInterval = 6

    /// How long the drawer waits when the pinned cache is empty — the one case
    /// where the deadline loses data instead of merely deferring it: with
    /// nothing on disk, a chat pinned server-side is in neither group and has no
    /// row anywhere (see the fallback below). Waiting is then the lesser evil, so
    /// this is roughly the length of the whole retry ladder: a booting container
    /// still gets to answer, and a genuinely dead endpoint still reports within
    /// a screenful of patience.
    static let coldPinnedDeadline: TimeInterval = 25

    /// The wait for one load, chosen by whether there is anything to fall back
    /// to. One value, one condition — the cache is the only thing that decides.
    static func pinnedDeadline(cachedPins: [ChatSummary]?) -> TimeInterval {
        (cachedPins?.isEmpty ?? true) ? coldPinnedDeadline : defaultPinnedDeadline
    }

    /// Loads both groups and writes them through to `cache`.
    ///
    /// Throws only when `/chats/list` failed, which is the one failure that
    /// changes the screen (a 401 signs the user out; a timeout leaves the
    /// cached list where it is).
    ///
    /// `pinnedDeadline` is the seam for tests; production leaves it nil and gets
    /// the cache-aware value from `pinnedDeadline(cachedPins:)`.
    static func load(
        client: OWUIClient,
        chatsKey: String,
        pinnedKey: String,
        cache: any ChatDrawerCache = DiskChatDrawerCache(),
        pinnedDeadline: TimeInterval? = nil
    ) async throws -> ChatListSections {
        // Read once, used twice: what is on the disk picks the deadline (a short
        // wait is only affordable when there is something to fall back to) and
        // it is the fallback itself, so the degraded path does not read it again.
        let cachedPins: [ChatSummary]? = cache.load([ChatSummary].self, key: pinnedKey)
        let deadline = pinnedDeadline ?? ChatDrawerLoader.pinnedDeadline(cachedPins: cachedPins)

        // The pinned request goes out first, in a task the loader owns rather
        // than an `async let`, so that it can be cancelled. Structured
        // concurrency *joins* an `async let` child when the scope exits: the
        // parent's error wins, but the child is still waited for, so a recents
        // failure would sit and wait for a pinned answer nobody is going to
        // read — a fast 401 arriving behind a slow `/chats/pinned`.
        let pinnedTask = Task { await fetchPinned(client, deadline: deadline) }

        let recents: [ChatSummary]
        do {
            recents = try await client.chatList()
        } catch {
            // Recents is the request the screen cannot render without, and its
            // error is the one the user should see, immediately.
            pinnedTask.cancel()
            throw error
        }

        let pinned: [ChatSummary]
        // An unstructured task does not inherit the caller's cancellation, so
        // without the handler a drawer closed mid-load leaves its `/chats/pinned`
        // request in flight until the deadline — up to `coldPinnedDeadline` of a
        // socket nobody is waiting on, and another load starting behind it.
        let outcome = await withTaskCancellationHandler {
            await pinnedTask.value
        } onCancel: {
            pinnedTask.cancel()
        }
        switch outcome {
        case let .answered(rows):
            // Worth keeping: this is what the next bad refresh falls back to.
            cache.save(rows, key: pinnedKey)
            pinned = rows
        case .unavailable:
            // A pinned list that did not answer is not a drawer with no chats,
            // and not a drawer with no pins either: whatever is on the disk
            // still names the pins, and the cache is deliberately not
            // overwritten with an empty list.
            //
            // The trap, stated honestly rather than sold as a graceful
            // degradation: if nothing is on disk — first launch, or a launch
            // after the cache aged out — a chat that *is* pinned server-side is
            // missing from the drawer entirely. `/chats/list` excludes pinned
            // rows and this group is empty, so there is no row anywhere to tap,
            // not merely a row without a label. It fixes itself on the next
            // refresh (pull, backgrounding, or reopening the drawer), which is
            // why there is no `include_pinned` fallback here: extra machinery
            // for a transient failure, and it would put pinned rows into
            // Recents with a badge that cannot be right and no way to unpin.
            pinned = cachedPins ?? []
        }

        let sections = ChatListSections(pinned: pinned, recents: recents)
        cache.save(sections.recents, key: chatsKey)
        return sections
    }

    /// The two outcomes of the pinned request. Never a throw: a drawer without
    /// a Pinned section is still the drawer with the chats the user came for.
    private enum Pinned: Sendable {
        case answered([ChatSummary])
        /// Failed, or answered after the deadline. To the drawer those are the
        /// same thing — nothing new, fall back to what is on the disk.
        case unavailable
    }

    /// `/chats/pinned`, with a ceiling on the wait.
    ///
    /// Whichever of the two children answers first decides, and the loser is
    /// cancelled rather than joined — that is the whole point of the group. A
    /// hanging request is dropped at the deadline instead of gating a list that
    /// answered instantly.
    private static func fetchPinned(
        _ client: OWUIClient, deadline: TimeInterval
    ) async -> Pinned {
        await withTaskGroup(of: Pinned.self) { group in
            group.addTask {
                do { return .answered(try await client.pinnedChats()) }
                catch { return .unavailable }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(deadline))
                return .unavailable
            }
            let first = await group.next() ?? .unavailable
            group.cancelAll()
            return first
        }
    }
}
