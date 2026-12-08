import Foundation
import Testing

@testable import TiAiKit

/// The drawer's grouping rule, tested without a view.
///
/// A row is built by decoding rather than by a memberwise initialiser, because
/// `ChatSummary` has no public one — the only way it is ever made is off a
/// server response. Going through the decoder also keeps the assumption these
/// tests rest on honest: a row off `/chats/list` has `pinned == false`, because
/// that response has no `pinned` key to set it.
private func row(_ id: String, updated: Int = 1_760_000_000, pinned: Bool? = nil) throws -> ChatSummary {
    let pin = pinned.map { ", \"pinned\": \($0)" } ?? ""
    let json = """
    {"id": "\(id)", "title": "\(id)", "updated_at": \(updated)\(pin)}
    """
    return try JSONDecoder().decode(ChatSummary.self, from: Data(json.utf8))
}

struct ChatListSectionsTests {
    /// Order is the server's. Nothing here re-sorts: the pin toggle does not
    /// bump `updated_at`, so a client-side sort would invent an ordering the
    /// server does not have and move rows the user did not touch.
    @Test func serverOrderIsPreservedWithinEachGroup() throws {
        // Deliberately not in `updated_at` order in either group.
        let pinned = [try row("p-old", updated: 100), try row("p-new", updated: 900)]
        let recents = [
            try row("r-a", updated: 300), try row("r-b", updated: 100), try row("r-c", updated: 200),
        ]
        let sections = ChatListSections(pinned: pinned, recents: recents)

        #expect(sections.pinned.map(\.id) == ["p-old", "p-new"])
        #expect(sections.recents.map(\.id) == ["r-a", "r-b", "r-c"])
    }

    /// `/chats/list` filters pinned rows out today, so no id can be in both
    /// lists. If a server ever stops doing that, the chat still appears once,
    /// in the group that can unpin it.
    @Test func aChatInBothListsIsShownOnceInThePinnedGroup() throws {
        let sections = ChatListSections(
            pinned: [try row("dup"), try row("p2")],
            recents: [try row("r1"), try row("dup"), try row("r2")])

        #expect(sections.pinned.map(\.id) == ["dup", "p2"])
        #expect(sections.recents.map(\.id) == ["r1", "r2"])
        #expect(sections.recents.filter { $0.id == "dup" }.isEmpty)
    }

    /// The view's condition for drawing the section at all, and the regression
    /// guard for the common case: nobody has pinned anything, so the drawer must
    /// show exactly what `/chats/list` returned, in the same order, with nothing
    /// dropped and no empty "Pinned" header above it. This is the state the app
    /// was in before pinned chats were a thing at all.
    @Test func emptyPinnedLeavesRecentsExactlyAsTheServerSentThem() throws {
        let list = [
            try row("r1", updated: 500), try row("r2", updated: 400),
            try row("r3", updated: 300), try row("r4", updated: 200),
        ]
        let sections = ChatListSections(pinned: [], recents: list)
        #expect(sections.recents == list)
        // Empty pinned group == no section. The other half of the condition is
        // in `pinnedIDsAreExactlyThePinnedRows`; asserting `![].isEmpty` on its
        // own would only test the standard library.
        #expect(sections.pinned.isEmpty)
    }

    @Test func pinnedIDsAreExactlyThePinnedRows() throws {
        let sections = ChatListSections(
            pinned: [try row("p1"), try row("p2")], recents: [try row("r1")])
        #expect(sections.pinnedIDs == ["p1", "p2"])
        // The "and a group with rows in it does draw a section" half.
        #expect(!sections.pinned.isEmpty)
        #expect(ChatListSections.empty.pinnedIDs.isEmpty)
    }

    @Test func emptyInputsAreEmpty() {
        #expect(ChatListSections(pinned: [], recents: []) == .empty)
    }

    /// The badge rule, which cannot be `chat.pinned`: neither `/chats/list` nor
    /// `/chats/search` sends the key, so a pinned chat found by search arrives
    /// with `pinned == false` and only the id set knows otherwise.
    @Test func isPinnedRecognisesAChatByNameOnly() throws {
        let sections = ChatListSections(pinned: [try row("p1")], recents: [try row("r1")])
        // A search hit: same id as a pinned chat, no `pinned` key anywhere.
        #expect(sections.isPinned(try row("p1")))
        #expect(!sections.isPinned(try row("r1")))
        // A response that does send the key still counts.
        #expect(sections.isPinned(try row("somewhere-else", pinned: true)))
    }

    /// The value is what goes to and comes back from the disk cache, so a cold
    /// launch can show both groups before the network has answered.
    ///
    /// Only the ids are asserted, and that is a real caveat rather than laziness:
    /// `ChatSummary` decodes its timestamps from `updated_at` but the synthesised
    /// encoder writes `updatedAt` (its `CodingKeys` is named `Keys`, so the
    /// synthesiser never sees the mapping), so a cached row comes back with
    /// epoch timestamps. That predates this file and applies equally to the chat
    /// list cache it sits next to; asserting on the dates would fail until that
    /// is fixed, and the grouping is what this type is responsible for.
    /// Tracked as tielou/tiai-app#61.
    @Test func groupStructureSurvivesACacheRoundTrip() throws {
        let sections = ChatListSections(
            pinned: [try row("p1", updated: 100)],
            recents: [try row("r1", updated: 200), try row("r2", updated: 100)])
        let data = try JSONEncoder().encode(sections)
        let back = try JSONDecoder().decode(ChatListSections.self, from: data)
        #expect(back.pinned.map(\.id) == ["p1"])
        #expect(back.recents.map(\.id) == ["r1", "r2"])
        #expect(back.pinnedIDs == sections.pinnedIDs)
    }
}
