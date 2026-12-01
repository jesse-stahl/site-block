import Foundation

public struct HTTPResponse: Sendable {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// Sends one request. URLSession in the app; a fake in tests, so no test ever reaches the network.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponse
}

public struct URLSessionTransport: HTTPTransport {
    /// Seconds a sync request may wait without data before it fails (URLSession's default is 60).
    public static let defaultTimeout: TimeInterval = 15

    public let timeout: TimeInterval

    public init(timeout: TimeInterval = Self.defaultTimeout) {
        self.timeout = timeout
    }

    /// The request as sent: with this transport's timeout.
    func prepared(_ request: URLRequest) -> URLRequest {
        var request = request
        request.timeoutInterval = timeout
        return request
    }

    public func send(_ request: URLRequest) async throws -> HTTPResponse {
        let (data, response) = try await URLSession.shared.data(for: prepared(request))
        return HTTPResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }
}
