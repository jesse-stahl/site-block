import Foundation
@testable import SiteBlockCore

/// Records requests and answers them from a queue of (status, body) replies. No reply left = offline.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    var requests: [URLRequest] = []
    var replies: [(Int, String)] = []

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.notConnectedToInternet) }
        let (status, body) = replies.removeFirst()
        return HTTPResponse(status: status, body: Data(body.utf8))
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
