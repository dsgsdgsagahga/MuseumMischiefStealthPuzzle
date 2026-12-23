import Foundation
import Security
import WebKit
import UIKit

@MainActor
struct CookieVault: CookieSnapshotStorage {
    let account: String

    init(account: String = "primary") {
        self.account = account
    }

    var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MuseumMischief") + ".contentCookies",
            kSecAttrAccount as String: account
        ]
    }

    func read() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultFailure(status: status) }
        return result as? Data
    }

    func write(_ data: Data) throws {
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, replacement in replacement } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VaultFailure(status: status) }
    }
}

private struct VaultFailure: Error { let status: OSStatus }

@MainActor
final class PlatformCookieJar: ContentCookieJar {
    let store: WKHTTPCookieStore

    init(store: WKHTTPCookieStore) { self.store = store }

    func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    func setCookie(_ cookie: HTTPCookie) async {
        await withCheckedContinuation { continuation in
            store.setCookie(cookie) { continuation.resume() }
        }
    }
}

@MainActor
final class ContentSession: NSObject, WKHTTPCookieStoreObserver {
    static let shared = ContentSession()
    let dataStore: WKWebsiteDataStore
    private let cookies: CookieSession
    private var observing = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private override init() {
        let store = WKWebsiteDataStore.default()
        dataStore = store
        cookies = CookieSession(jar: PlatformCookieJar(store: store.httpCookieStore), storage: CookieVault())
        super.init()
    }

    func prepare() async {
        await cookies.prepare()
        if !observing {
            dataStore.httpCookieStore.add(self)
            observing = true
        }
    }

    func capture() async {
        await prepare()
        await cookies.capture()
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { await cookies.capture() }
    }

    func saveForBackground() {
        guard observing, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save site preferences") { [weak self] in
            Task { @MainActor in self?.finishBackgroundSave() }
        }
        Task {
            await capture()
            finishBackgroundSave()
        }
    }

    private func finishBackgroundSave() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

enum CookieSnapshot {
    private struct Identity: Hashable {
        let domain: String
        let path: String
        let name: String

        init(_ cookie: HTTPCookie) {
            domain = cookie.domain.lowercased()
            path = cookie.path
            name = cookie.name
        }
    }

    static func encode(_ cookies: [HTTPCookie], now: Date = Date()) throws -> Data {
        let records: [[String: Any]] = cookies.filter { $0.expiresDate.map { $0 > now } ?? true }.map { cookie in
            var properties = cookie.properties ?? [:]
            if let expiry = cookie.expiresDate {
                properties[.expires] = expiry
                properties.removeValue(forKey: .maximumAge)
            }
            return properties.reduce(into: [:]) { result, pair in
                let value = (pair.value as? URL)?.absoluteString ?? pair.value
                if PropertyListSerialization.propertyList([value], isValidFor: .binary) {
                    result[pair.key.rawValue] = value
                }
            }
        }
        return try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0)
    }

    static func decode(_ data: Data?, now: Date = Date()) -> [HTTPCookie] {
        guard let data, let records = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [[String: Any]] else { return [] }
        return records.compactMap { record in
            let properties = Dictionary(uniqueKeysWithValues: record.map { (HTTPCookiePropertyKey(rawValue: $0.key), $0.value) })
            guard let cookie = HTTPCookie(properties: properties), cookie.expiresDate.map({ $0 > now }) ?? true else { return nil }
            return cookie
        }
    }

    static func missing(saved: [HTTPCookie], current: [HTTPCookie]) -> [HTTPCookie] {
        let existing = Set(current.map(Identity.init))
        return saved.filter { !existing.contains(Identity($0)) }
    }
}

@MainActor
protocol CookieSnapshotStorage {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

@MainActor
protocol ContentCookieJar: AnyObject {
    func allCookies() async -> [HTTPCookie]
    func setCookie(_ cookie: HTTPCookie) async
}

@MainActor
final class CookieSession {
    private let jar: any ContentCookieJar
    private let storage: any CookieSnapshotStorage
    private var preparation: Task<Void, Never>?
    private var snapshotGeneration = 0

    init(jar: any ContentCookieJar, storage: any CookieSnapshotStorage) {
        self.jar = jar
        self.storage = storage
    }

    func prepare() async {
        if let preparation { await preparation.value; return }
        let task = Task { @MainActor in
            let saved = CookieSnapshot.decode(try? storage.read())
            let current = await jar.allCookies()
            for cookie in CookieSnapshot.missing(saved: saved, current: current) {
                await jar.setCookie(cookie)
            }
        }
        preparation = task
        await task.value
    }

    func capture() async {
        await prepare()
        snapshotGeneration += 1
        let generation = snapshotGeneration
        let cookies = await jar.allCookies()
        guard generation == snapshotGeneration, let data = try? CookieSnapshot.encode(cookies) else { return }
        try? storage.write(data)
    }
}
