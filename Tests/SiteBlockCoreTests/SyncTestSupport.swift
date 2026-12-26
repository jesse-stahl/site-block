import Foundation
@testable import SiteBlockCore

/// Records requests and answers them from a queue of (status, body) replies. No reply left = offline.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    var requests: [URLRequest] = []
    var replies: [(Int, String)] = []
    /// Headers on every reply.
    var replyHeaders: [String: String] = [:]

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.notConnectedToInternet) }
        let (status, body) = replies.removeFirst()
        return HTTPResponse(status: status, body: Data(body.utf8), headers: replyHeaders)
    }

    /// The JSON body of request `index`.
    func body(_ index: Int) -> [String: Any] {
        guard index < requests.count, let data = requests[index].httpBody,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

final class ManualClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_796_126_400)
}

/// Holds each request until the test answers it, so a test can act (sign out) while a request is in flight.
final class SuspendedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<HTTPResponse, Error>?

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            waiting = continuation
            lock.unlock()
        }
    }

    /// Waits until a request is in flight.
    func waitForRequest() async throws {
        for _ in 0..<2000 {
            lock.lock()
            let ready = waiting != nil
            lock.unlock()
            if ready { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw URLError(.timedOut)
    }

    func answer(_ status: Int, _ body: String) {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume(returning: HTTPResponse(status: status, body: Data(body.utf8)))
    }
}
