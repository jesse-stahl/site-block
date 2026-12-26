import XCTest
@testable import SiteBlockCore

final class HTTPTransportTests: XCTestCase {

    /// Sync requests time out quickly, so a stalled network can't hold a sync open for URLSession's 60 s default.
    func testURLSessionTransportGivesRequestsAShortTimeout() {
        let request = URLRequest(url: URL(string: "https://example.invalid/x")!)
        XCTAssertEqual(URLSessionTransport.defaultTimeout, 15)
        XCTAssertEqual(URLSessionTransport().prepared(request).timeoutInterval, 15)
        XCTAssertEqual(URLSessionTransport(timeout: 5).prepared(request).timeoutInterval, 5)
    }
}
