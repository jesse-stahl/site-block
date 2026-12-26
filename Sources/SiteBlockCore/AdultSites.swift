import Foundation

/// The "Adult sites" category: where its list comes from, the limits it must satisfy, and how an
/// untrusted download is reduced to bare, validated host names.
public enum AdultSites {

    /// StevenBlack/hosts (MIT), the porn-only alternate. Lines look like `0.0.0.0 domain`.
    public static let listURL = URL(
        string: "https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn-only/hosts")!

    public static let maxDownloadBytes = 10_000_000
    static let minDomains = 10_000
    /// Kept below `HostsFile.maxHosts` so the category plus the user's own domains always fits.
    static let maxDomains = 200_000

    /// Local-only names that look like domains but must never be redirected.
    private static let reservedTLDs: Set<String> = ["localhost", "localdomain", "local"]

    /// Extract the domains from a downloaded hosts file. Only the name is ever taken — the address
    /// column is discarded (we write our own loopback addresses). Throws `AdultListRejection` if
    /// the result can't be a healthy copy of the list.
    static func parse(_ data: Data, previousCount: Int) throws -> [String] {
        guard data.count <= maxDownloadBytes else { throw AdultListRejection.tooLarge }

        var domains: [String] = []
        var seen = Set<String>()
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "0.0.0.0",
                  let host = entry(from: String(fields[1])), seen.insert(host).inserted else { continue }
            domains.append(host)
        }

        guard domains.count >= minDomains else { throw AdultListRejection.tooFew }
        guard domains.count <= maxDomains else { throw AdultListRejection.tooMany }
        guard domains.count * 2 >= previousCount else { throw AdultListRejection.shrank }
        return domains
    }

    /// The host to block for one listed name, or nil if it isn't a clean domain. `Domain.normalize`
    /// decides validity, but its result isn't used directly: it strips `www.`, and since this list
    /// is not expanded, that would leave a listed `www.` host unblocked.
    static func entry(from raw: String) -> String? {
        let name = raw.lowercased()
        let bare = name.hasPrefix("www.") ? String(name.dropFirst(4)) : name
        guard Domain.normalize(name) == bare, Domain.isValidHost(name),
              let tld = bare.split(separator: ".").last, !reservedTLDs.contains(String(tld)) else { return nil }
        return name
    }
}

/// Why a downloaded list was refused.
public enum AdultListRejection: Error, Equatable {
    case tooLarge, tooFew, tooMany
    /// Under half the size of the cached list.
    case shrank
}

/// The category's hosts, exactly as they will be written (no subdomain expansion).
public struct AdultSiteList: Codable, Equatable, Sendable {

    public let domains: [String]
    /// When the full list was downloaded; nil for the short built-in list or one recovered from
    /// the live block.
    public let updated: Date?

    public var isFallback: Bool { updated == nil }
    public var isBuiltIn: Bool { self == .builtIn }

    /// The category's hosts among those live in the system, for when the cache is unusable: falling
    /// back to the built-in list would unblock nearly all of them without the gate. Nil if the live
    /// block doesn't hold more than the built-in list.
    static func recovered(from live: [String]) -> AdultSiteList? {
        let expanded = Domain.expandedHosts(in: Set(live))
        var seen = Set(builtIn.domains)
        let rest = live.filter { !expanded.contains($0) && AdultSites.entry(from: $0) == $0 && seen.insert($0).inserted }
        guard rest.count > builtIn.domains.count else { return nil }
        return AdultSiteList(domains: builtIn.domains + rest, updated: nil)
    }

    /// Major adult sites, enforced until the full list has been downloaded. Hosts entries match
    /// exactly, so the `www.` form is listed too.
    public static let builtIn = AdultSiteList(domains: [
        "4tube.com", "adultfriendfinder.com", "beeg.com", "bongacams.com", "brazzers.com",
        "cam4.com", "camsoda.com", "chaturbate.com", "drtuber.com", "eporner.com", "fansly.com",
        "hclips.com", "hqporner.com", "livejasmin.com", "manyvids.com", "motherless.com",
        "myfreecams.com", "nhentai.net", "onlyfans.com", "porn.com", "pornhub.com",
        "porntrex.com", "redtube.com", "rule34.xxx", "spankbang.com", "stripchat.com",
        "sunporno.com", "thumbzilla.com", "tnaflix.com", "tube8.com", "txxx.com",
        "xhamster.com", "xnxx.com", "xvideos.com", "youjizz.com", "youporn.com",
    ].flatMap { [$0, "www.\($0)"] }, updated: nil)
}

/// Downloads the raw list (URLSession in production, a fake in tests).
public protocol AdultListFetching: Sendable {
    func fetchAdultList() async throws -> Data
}

/// Loads, refreshes and caches the category list. An actor so reading and parsing ~77,000 lines
/// never happens on the main thread. The cache is its own file, apart from `blocklist.json`.
public actor AdultSiteSource {

    private let store: JSONFileStore<AdultSiteList>
    private let fetcher: AdultListFetching
    /// Why the latest download couldn't be cached (nil if it was).
    public private(set) var saveFailure: String?

    public init(cacheURL: URL, fetcher: AdultListFetching) {
        self.store = JSONFileStore(url: cacheURL, empty: { AdultSiteList(domains: [], updated: nil) })
        self.fetcher = fetcher
    }

    /// The default cache location, next to the block list.
    public static func defaultCacheURL() -> URL {
        BlockListStore.defaultURL().deletingLastPathComponent().appendingPathComponent("adultsites.json")
    }

    /// The cached list, or the short built-in one if nothing usable is cached.
    public func load() -> AdultSiteList { cached() ?? .builtIn }

    /// Download a fresh list and cache it. Throws, leaving the cache untouched, if the download
    /// fails or is rejected.
    public func refresh(now: Date) async throws -> AdultSiteList {
        let data = try await fetcher.fetchAdultList()
        let domains = try AdultSites.parse(data, previousCount: cached()?.domains.count ?? 0)
        let list = AdultSiteList(domains: domains, updated: now)
        // A failed save still leaves a good list to enforce now; the next launch downloads again.
        do {
            try store.save(list)
            saveFailure = nil
        } catch {
            saveFailure = error.localizedDescription
        }
        return list
    }

    /// The cache is a user-writable file, so it gets the same checks as a download.
    private func cached() -> AdultSiteList? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: store.url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue, size <= 2 * AdultSites.maxDownloadBytes,
              let list = try? store.load(), !list.isFallback,
              (AdultSites.minDomains...AdultSites.maxDomains).contains(list.domains.count),
              list.domains.allSatisfy({ AdultSites.entry(from: $0) == $0 }) else { return nil }
        return list
    }
}

/// The exact host set the system should be enforcing, with the digest used to verify it.
struct DesiredHosts: Sendable {

    let own: [String]
    let adult: AdultSiteList?
    let hosts: [String]
    let digest: String

    /// The user's own (already expanded) hosts, then the category's hosts not among them.
    init(own: [String], adult: AdultSiteList?) {
        self.own = own
        self.adult = adult
        let ownSet = Set(own)
        hosts = own + (adult?.domains ?? []).filter { !ownSet.contains($0) }
        digest = HostsFile.digest(of: hosts)
    }
}
