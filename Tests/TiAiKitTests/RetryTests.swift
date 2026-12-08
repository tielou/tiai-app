import Foundation
import Testing

@testable import TiAiKit

/// Issue #39: a transient failure on an idempotent read is retried with backoff,
/// while a 4xx (a real answer, not a blip) and a mutating POST are not. The
/// classification itself is pinned in `onlySomeFailuresAreWorthRetrying`; these
/// drive the retry *loop* end to end through a transport, with the backoff
/// ladder zeroed so the full ladder runs instantly instead of sleeping ~17 s.
struct RetryTests {
    /// A transport that fails the first `failFirst` requests, then succeeds.
    /// A `.status` failure comes back as an HTTP response (so `validate` turns
    /// it into the matching `APIError`); `.unreachable` throws at the transport,
    /// which is how a connection reset actually surfaces.
    private final class FlakyTransport: APITransport, @unchecked Sendable {
        enum Failure { case status(Int), unreachable }
        private(set) var calls = 0
        let failFirst: Int
        let failure: Failure
        init(failFirst: Int, failure: Failure) {
            self.failFirst = failFirst
            self.failure = failure
        }
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            calls += 1
            let url = request.url!
            if calls <= failFirst {
                switch failure {
                case .unreachable:
                    throw APIError.unreachable("connection reset")
                case .status(let code):
                    let r = HTTPURLResponse(url: url, statusCode: code,
                                            httpVersion: nil, headerFields: nil)!
                    return (Data("{}".utf8), r)
                }
            }
            let r = HTTPURLResponse(url: url, statusCode: 200,
                                    httpVersion: nil, headerFields: nil)!
            return (Data(#"{"data":[]}"#.utf8), r)
        }
        func bytes(_ request: URLRequest) async throws -> (ByteStream, HTTPURLResponse) {
            fatalError("models do not stream")
        }
    }

    /// A request that never answers, failing the way a dropped connection does
    /// once it is cancelled. The sleep is the point: a real URLSession honours
    /// cancellation, and so does this.
    private final class HangingTransport: APITransport, @unchecked Sendable {
        // Safe only because one task touches it at a time: the test reads
        // `calls` back after the request's task has finished.
        private(set) var calls = 0
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            calls += 1
            try await Task.sleep(for: .seconds(60))
            throw APIError.unreachable("never answers")
        }
        func bytes(_ request: URLRequest) async throws -> (ByteStream, HTTPURLResponse) {
            fatalError("models do not stream")
        }
    }

    private func client(_ transport: FlakyTransport) -> OWUIClient {
        var c = OWUIClient(
            server: Server(baseURL: URL(string: "https://test.invalid")!, token: "t"),
            transport: transport)
        c.retryLadder = [0, 0, 0, 0, 0]
        return c
    }

    /// The hanging transport gets the production ladder — the point is that
    /// cancellation wins over it, not that the ladder is fast.
    private func client(_ transport: HangingTransport) -> OWUIClient {
        OWUIClient(
            server: Server(baseURL: URL(string: "https://test.invalid")!, token: "t"),
            transport: transport)
    }

    @Test func aTransientGETFailureIsRetriedThenSucceeds() async throws {
        let t = FlakyTransport(failFirst: 2, failure: .status(503))
        let models = try await client(t).models()
        #expect(models.isEmpty)
        #expect(t.calls == 3, "two 503s then the success")
    }

    @Test func aConnectionErrorGETIsRetriedThenSucceeds() async throws {
        let t = FlakyTransport(failFirst: 1, failure: .unreachable)
        _ = try await client(t).models()
        #expect(t.calls == 2, "a dropped connection is retried like any blip")
    }

    @Test func aGETGivesUpAfterTheLadderRunsOut() async throws {
        let t = FlakyTransport(failFirst: 99, failure: .status(503))
        await #expect(throws: APIError.self) { try await client(t).models() }
        // GETs get the full six attempts (five sleeps + the first try); the
        // point of the bound is that a genuinely-down server still reports.
        #expect(t.calls == 6)
    }

    @Test func a401IsNotRetried() async throws {
        // A 401 is a real answer ("signed out"), not a blip; retrying it six
        // times would just delay the login prompt and hammer the server.
        let t = FlakyTransport(failFirst: 99, failure: .status(401))
        await #expect(throws: APIError.self) { try await client(t).models() }
        #expect(t.calls == 1)
    }

    /// Cancellation has to stop the ladder, and it does not for free: a
    /// cancelled URLSession request surfaces as `.unreachable`, which counts as
    /// *transient*, so a ladder that only classifies failures burns its
    /// remaining attempts on a request whose caller has already gone away.
    @Test func aCancelledRequestDoesNotKeepRetrying() async throws {
        let t = HangingTransport()
        let task = Task { try await client(t).models() }
        try await Task.sleep(for: .milliseconds(100))  // the request is in flight
        task.cancel()

        var error: (any Error)?
        do { _ = try await task.value } catch let caught { error = caught }
        #expect(error is CancellationError, "cancelled, not retried into a transport error")
        #expect(t.calls == 1, "the ladder stops where the caller stopped")
    }

    /// The other half: the backoff sleep is where a cancellation that landed
    /// during an attempt used to be swallowed (`try?`), after which the loop
    /// took another attempt anyway. This transport never notices cancellation,
    /// so only the sleep can stop it.
    @Test func aCancellationDuringTheBackoffStopsTheLadder() async throws {
        let t = FlakyTransport(failFirst: 99, failure: .unreachable)
        var c = client(t)
        // Not zeroed this time: the ladder has to still be waiting between
        // attempts when the cancellation lands.
        c.retryLadder = [5, 5, 5, 5, 5]
        let task = Task { try await c.models() }
        try await Task.sleep(for: .milliseconds(100))  // first attempt already failed
        task.cancel()

        var error: (any Error)?
        do { _ = try await task.value } catch let caught { error = caught }
        #expect(error is CancellationError, "the backoff sleep re-raised the cancellation")
        #expect(t.calls == 1, "no second attempt after the caller went away")
    }
}
