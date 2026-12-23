import Security
import WebKit
import XCTest
@testable import Museum_Mischief

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    static var reply: (URLRequest) throws -> (Int, String) = { _ in (500, "") }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, body) = try Self.reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class StartupTests: XCTestCase {
    let parameters = EntryParameters(systemVersion: "18.6", language: "ru", deviceModel: "iphone14,6", country: "AE")

    func testSessionCookieRestoration() throws {
        let url = URL(string: "https://example.test")!
        let cookie = try XCTUnwrap(HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": "session=abc; Path=/; Secure; HttpOnly"],
            for: url).first)
        let restored = CookieSnapshot.decode(try CookieSnapshot.encode([cookie]))
        let value = try XCTUnwrap(restored.first)
        XCTAssertEqual(value.value, "abc")
        XCTAssertTrue(value.isSecure && value.isHTTPOnly && value.isSessionOnly)
        XCTAssertEqual(CookieSnapshot.missing(saved: restored, current: [cookie]).count, 0)
    }

    @MainActor func testCookieRestoreFromKeychainToFreshWebKitStore() async throws {
        let vault = CookieVault(account: "test-" + UUID().uuidString)
        defer { SecItemDelete(vault.query as CFDictionary) }
        let first = WKWebsiteDataStore.nonPersistent()
        let second = WKWebsiteDataStore.nonPersistent()
        let before = PlatformCookieJar(store: first.httpCookieStore)
        let after = PlatformCookieJar(store: second.httpCookieStore)
        let cookie = try XCTUnwrap(HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": "session=abc; Path=/; Secure; HttpOnly"],
            for: URL(string: "https://example.test/")!).first)
        await before.setCookie(cookie)
        await CookieSession(jar: before, storage: vault).capture()
        XCTAssertNotNil(try vault.read())
        await CookieSession(jar: after, storage: vault).prepare()
        let restored = await after.allCookies()
        XCTAssertEqual(restored.map(\.value), ["abc"])
        XCTAssertTrue(restored.allSatisfy { $0.isSecure && $0.isHTTPOnly })
    }

    func testExpiredAndBrokenCookieSnapshotsAreIgnored() throws {
        let now = Date()
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "old", .domain: "example.test", .path: "/",
            .expires: now.addingTimeInterval(60)
        ]))
        let snapshot = try CookieSnapshot.encode([cookie], now: now)
        XCTAssertEqual(CookieSnapshot.decode(snapshot, now: now).count, 1)
        XCTAssertTrue(CookieSnapshot.decode(snapshot, now: now.addingTimeInterval(120)).isEmpty)
        XCTAssertTrue(CookieSnapshot.decode(Data("broken".utf8)).isEmpty)
    }

    func testRequestIsFreshAndTimeLimited() {
        let configuration = RequestPolicy.configuration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 15)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 15)
        let request = EntryClient.request(for: parameters)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache, no-store, max-age=0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Pragma"), "no-cache")
        XCTAssertEqual(EntryParameters.primaryLanguage(from: ["PT-BR"]), "pt")
        XCTAssertEqual(EntryParameters.primaryLanguage(from: []), "en")
    }

    @MainActor private func model(_ defaults: UserDefaults) -> StartupViewModel {
        let config = RequestPolicy.configuration()
        config.protocolClasses = [StubProtocol.self]
        return StartupViewModel(store: EntryStore(storage: defaults),
                                client: EntryClient(session: URLSession(configuration: config)), parameters: parameters)
    }

    @MainActor func testStartupAndRestoredAddress() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("corrupt".utf8), forKey: "savedEntry")
        let address = "https://example.test/a?x=1%2B2#fragment"
        StubProtocol.reply = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.timeoutInterval, 15)
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            XCTAssertEqual(components.scheme, "https")
            XCTAssertEqual(components.host, "gtappinfo.top")
            XCTAssertEqual(components.path, "/ios-vdm-35/server.php")
            let item = try XCTUnwrap(components.queryItems?.first)
            XCTAssertEqual(item.name, "token")
            XCTAssertEqual(Data(base64Encoded: item.value ?? ""), Data("p=Bs2675kDjkb5Ga&os=18.6&lng=ru&devicemodel=iphone14,6&country=AE".utf8))
            return (200, " key # " + address + "\n")
        }
        let first = model(defaults)
        XCTAssertEqual(first.route, .loading)
        await first.start()
        let url = URL(string: address)!
        XCTAssertEqual(first.route, .content(url))
        XCTAssertEqual(EntryStore(storage: defaults).load(), SavedEntry(token: "key", address: address))
        StubProtocol.reply = { _ in XCTFail("Unexpected repeat request"); return (500, "") }
        let next = model(defaults)
        XCTAssertEqual(next.route, .content(url))
        await next.start()
        first.openGame()
        await first.start()
        XCTAssertEqual(first.route, .game)
        XCTAssertEqual(model(defaults).route, .content(url))
    }

    @MainActor func testFallbacksAllowNextLaunchToRetry() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for (code, body) in [(200, " #https://example.test"), (200, "key#http://example.test"),
                             (200, "key#https:///"), (200, "key#https://bad host"), (200, "invalid"),
                             (200, ""), (503, "key#https://example.test"), (0, ""), (-1, "")] {
            StubProtocol.reply = { _ in
                if code == 0 { throw URLError(.timedOut) }
                if code == -1 { throw URLError(.notConnectedToInternet) }
                return (code, body)
            }
            let startup = model(defaults)
            await startup.start()
            XCTAssertEqual(startup.route, .game)
            XCTAssertNil(EntryStore(storage: defaults).load())
        }
        StubProtocol.reply = { _ in (200, "ok#https://example.test/") }
        let retry = model(defaults)
        await retry.start()
        XCTAssertEqual(retry.route, .content(URL(string: "https://example.test/")!))
    }
}
