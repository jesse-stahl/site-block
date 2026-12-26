import XCTest
@testable import SiteBlockCore

@MainActor
final class DeviceAuthTests: XCTestCase {

    let config = SyncConfig(projectID: "nell-abc", apiKey: "AIzaTESTKEY123")

    func testSignInKeepsOnlyTheRefreshToken() async throws {
        let http = FakeTransport()
        http.replies = [(200, #"{"idToken":"id1","refreshToken":"r1","expiresIn":"3600"}"#)]
        let tokens = MemoryTokenStore()
        let clock = ManualClock()
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens, clock: { clock.now })
        try await auth.signIn(password: "hunter2-password")
        XCTAssertEqual(tokens.token, "r1")
        XCTAssertTrue(auth.isSignedIn)
        XCTAssertEqual(http.requests[0].url?.absoluteString,
                       "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=AIzaTESTKEY123")
        XCTAssertEqual(http.body(0)["email"] as? String, "mac-device@nell.invalid")
        let id = try await auth.idToken()
        XCTAssertEqual(id, "id1")
        XCTAssertEqual(http.requests.count, 1)
    }

    func testRefreshesShortlyBeforeExpiry() async throws {
        let http = FakeTransport()
        http.replies = [(200, #"{"id_token":"id2","refresh_token":"r2","expires_in":"3600"}"#)]
        let tokens = MemoryTokenStore("r1")
        let clock = ManualClock()
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens, clock: { clock.now })
        let first = try await auth.idToken()
        XCTAssertEqual(first, "id2")
        XCTAssertEqual(tokens.token, "r2")
        XCTAssertEqual(http.requests[0].url?.absoluteString, "https://securetoken.googleapis.com/v1/token?key=AIzaTESTKEY123")
        XCTAssertEqual(String(decoding: http.requests[0].httpBody ?? Data(), as: UTF8.self), "grant_type=refresh_token&refresh_token=r1")
        clock.now = clock.now.addingTimeInterval(3200)
        _ = try await auth.idToken()
        XCTAssertEqual(http.requests.count, 1, "more than 5 minutes left: cached")
        clock.now = clock.now.addingTimeInterval(200)
        http.replies = [(200, #"{"id_token":"id3","expires_in":"3600"}"#)]
        let next = try await auth.idToken()
        XCTAssertEqual(next, "id3")
        XCTAssertEqual(tokens.token, "r2")
    }

    func testARevokedRefreshTokenSignsOut() async {
        let http = FakeTransport()
        http.replies = [(400, #"{"error":{"code":400,"message":"TOKEN_EXPIRED"}}"#)]
        let tokens = MemoryTokenStore("r1")
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens)
        do {
            _ = try await auth.idToken()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SyncError, .auth("TOKEN_EXPIRED"))
        }
        XCTAssertNil(tokens.token)
        XCTAssertFalse(auth.isSignedIn)
    }

    func testAWrongPasswordIsNeverEchoed() async {
        let http = FakeTransport()
        http.replies = [(400, #"{"error":{"code":400,"message":"INVALID_LOGIN_CREDENTIALS"}}"#)]
        let tokens = MemoryTokenStore()
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens)
        do {
            try await auth.signIn(password: "hunter2-password")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SyncError, .auth("INVALID_LOGIN_CREDENTIALS"))
            XCTAssertFalse(error.localizedDescription.contains("hunter2"))
        }
        XCTAssertNil(tokens.token)
    }

    func testNeedsConfigAndASignIn() async {
        let auth = DeviceAuth(config: SyncConfig(), transport: FakeTransport(), tokens: MemoryTokenStore())
        do { _ = try await auth.idToken(); XCTFail("expected an error") } catch { XCTAssertEqual(error as? SyncError, .notConfigured) }
        let configured = DeviceAuth(config: config, transport: FakeTransport(), tokens: MemoryTokenStore())
        do { _ = try await configured.idToken(); XCTFail("expected an error") } catch { XCTAssertEqual(error as? SyncError, .notSignedIn) }
        XCTAssertFalse(SyncConfig(projectID: "Bad Project", apiKey: "AIzaTESTKEY123").isComplete)
        XCTAssertTrue(config.isComplete)
    }

    func testARefreshThatAnswersAfterSignOutIsDropped() async throws {
        let http = SuspendedTransport()
        let tokens = MemoryTokenStore("r1")
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens)
        let pending = Task { try await auth.idToken() }
        try await http.waitForRequest()
        try auth.signOut()
        http.answer(200, #"{"id_token":"id2","refresh_token":"r2","expires_in":"3600"}"#)
        do {
            _ = try await pending.value
            XCTFail("a refresh from before the sign-out returned a token")
        } catch {
            XCTAssertEqual(error as? SyncError, .notSignedIn)
        }
        XCTAssertNil(tokens.token, "the old session's refresh token was saved after sign-out")
        XCTAssertFalse(auth.isSignedIn)
        do {
            _ = try await auth.idToken()
            XCTFail("an ID token was cached for the old session")
        } catch {
            XCTAssertEqual(error as? SyncError, .notSignedIn)
        }
    }

    func testAStaleRevokedRefreshDoesNotSignOutTheNextSession() async throws {
        let http = SuspendedTransport()
        let tokens = MemoryTokenStore("r1")
        let auth = DeviceAuth(config: config, transport: http, tokens: tokens)
        let pending = Task { try await auth.idToken() }
        try await http.waitForRequest()
        try auth.signOut()
        tokens.token = "r9" // the next session's sign-in
        http.answer(400, #"{"error":{"code":400,"message":"TOKEN_EXPIRED"}}"#)
        _ = try? await pending.value
        XCTAssertEqual(tokens.token, "r9")
    }

    func testSignOutBumpsTheSession() throws {
        let auth = DeviceAuth(config: config, transport: FakeTransport(), tokens: MemoryTokenStore("r1"))
        let before = auth.session
        try auth.signOut()
        XCTAssertNotEqual(auth.session, before)
    }
}
