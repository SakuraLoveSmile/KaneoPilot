import Foundation
import CoreFoundation
import CryptoKit

enum SoftwareUpdateError: LocalizedError {
    case invalid(String)
    case transport(String)
    case installation(String)
    /// A GitHub response kept structured for rate-limit classification; the body is already bounded.
    case http(status: Int, headers: [String: String], body: String)
    /// A URLSession connectivity failure. Certificate and redirect violations are `.invalid` instead.
    case network(URLError.Code)

    var errorDescription: String? {
        switch self {
        case .invalid(let message), .transport(let message), .installation(let message): return message
        case .http(let status, _, _): return "更新来源返回 HTTP \(status)"
        case .network(let code): return "网络请求失败（URLError \(code.rawValue)）"
        }
    }
}

/// Which channel a build belongs to: a dev build sorts below a test build of the same base, which
/// sorts below the stable release it is a candidate for.
enum SoftwareUpdateKind: Int, Comparable, Sendable {
    case dev = 0, test = 1, stable = 2
    var name: String { self == .stable ? "stable" : (self == .test ? "test" : "dev") }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The update channel the App follows. A channel offers its own builds and every more stable one.
enum SoftwareUpdateChannel: String, CaseIterable, Sendable {
    /// Two lines only: the stable releases from `main`, and the dev builds from `dev`. Task-branch
    /// `-test.N` builds are no longer published to any channel the App follows.
    case stable, dev
    var displayName: String {
        switch self { case .stable: return "正式版"; case .dev: return "开发版" }
    }
    var followsPrereleases: Bool { self == .dev }
    func allows(_ kind: SoftwareUpdateKind) -> Bool {
        switch kind {
        case .stable: return true
        case .dev: return followsPrereleases
        case .test: return false
        }
    }
    /// Stored value: an explicit channel; older records named "test" (a channel the App no longer has)
    /// and the boolean `receivesTestBuilds` switch both land on the dev line. A missing record keeps the
    /// dev line, which is what the old build did for a default of "test".
    static func stored(_ raw: String?, legacyTestBuilds: Bool?) -> SoftwareUpdateChannel {
        if let raw, let channel = SoftwareUpdateChannel(rawValue: raw) { return channel }
        if let raw, raw == "test" { return .dev }
        if let legacyTestBuilds { return legacyTestBuilds ? .dev : .stable }
        return .dev
    }
}

/// The version grammar shared with the release pipeline, the installer helper and Android
/// (docs/build-release.md and scripts/tests/fixtures/update-version-vectors.json): `X.Y.Z` is a
/// stable release, `X.Y.Z-test.B` a test build and `X.Y.Z-dev.B` a dev build, whose B is the
/// Actions build number. A dev build sorts below a test build of the same base, which sorts below
/// that base's stable release; builds of one kind sort by B.
/// Parsing works on ASCII bytes so look-alike digits and trailing whitespace never pass.
struct SoftwareVersion: Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    /// B of `X.Y.Z-test.B` or `X.Y.Z-dev.B`; nil for a stable release.
    let serial: Int?
    let kind: SoftwareUpdateKind

    var isTest: Bool { kind == .test }
    var isDev: Bool { kind == .dev }
    var isPrerelease: Bool { kind != .stable }

    init(_ value: String) throws {
        try self.init(bytes: Array(value.utf8))
    }

    /// A release tag is `v` followed by a version.
    init(tag: String) throws {
        let bytes = Array(tag.utf8)
        guard bytes.first == UInt8(ascii: "v") else {
            throw SoftwareUpdateError.invalid("Release 标签必须是 v 加版本号")
        }
        try self.init(bytes: Array(bytes.dropFirst()))
    }

    private init(bytes: [UInt8]) throws {
        let invalid = SoftwareUpdateError.invalid("版本格式无效，必须是 MAJOR.MINOR.PATCH 正式版、MAJOR.MINOR.PATCH-test.N 测试版或 MAJOR.MINOR.PATCH-dev.N 开发版")
        let parts = bytes.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4 else { throw invalid }
        var patchPart = parts[2]
        var kind = SoftwareUpdateKind.stable
        var serial: Int?
        if parts.count == 4 {
            guard let matched = [("-test", SoftwareUpdateKind.test), ("-dev", .dev)].first(where: { marker, _ in
                let bytes = Array(marker.utf8)
                return patchPart.count > bytes.count && patchPart.suffix(bytes.count).elementsEqual(bytes)
            }), let build = Self.decimal(parts[3], allowsZero: false) else { throw invalid }
            patchPart = patchPart.dropLast(matched.0.utf8.count)
            kind = matched.1
            serial = build
        }
        guard let major = Self.decimal(parts[0], allowsZero: true),
              let minor = Self.decimal(parts[1], allowsZero: true),
              let patch = Self.decimal(patchPart, allowsZero: true) else { throw invalid }
        self.major = major; self.minor = minor; self.patch = patch; self.kind = kind; self.serial = serial
    }

    /// One to nine ASCII digits without a leading zero. A test build's B may not be zero.
    private static func decimal(_ digits: ArraySlice<UInt8>, allowsZero: Bool) -> Int? {
        guard (1...9).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        if digits.first == 48 { return allowsZero && digits.count == 1 ? 0 : nil }
        var result = 0
        for digit in digits { result = result * 10 + Int(digit - 48) }
        return result
    }

    /// An app build number (CFBundleVersion) as an integer; nil when it is not 1–18 ASCII digits.
    static func buildNumber(_ text: String) -> Int? {
        let digits = Array(text.utf8)
        guard (1...18).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        var result = 0
        for digit in digits { result = result * 10 + Int(digit - 48) }
        return result
    }

    /// The update rule shared with the installer helper and the Android client: a candidate must sort
    /// strictly above the installed version. Between two stable versions the build number never matters;
    /// when either side is a test build the candidate's build number must also be strictly higher, and an
    /// installed build number that is not an integer never qualifies.
    static func isUpdate(installed: SoftwareVersion, installedBuild: String,
                         candidate: SoftwareVersion, candidateBuild: Int) -> Bool {
        guard candidate > installed else { return false }
        guard installed.isPrerelease || candidate.isPrerelease else { return true }
        guard let current = buildNumber(installedBuild) else { return false }
        return candidateBuild > current
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        return (lhs.serial ?? 0) < (rhs.serial ?? 0)
    }
}

enum SoftwareUpdateSource {
    static let repository = "SakuraLoveSmile/KaneoPilot"
    static let latestURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    /// Test builds are pre-releases, which `/releases/latest` never returns; the list is read only
    /// while the test channel is on.
    static let releaseListURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=100")!
    static let releasesURL = URL(string: "https://github.com/\(repository)/releases")!
    /// The one fixed static update index (docs/build-release.md, "软件更新静态索引（v1）").
    static let updateIndexURL = URL(string: "https://raw.githubusercontent.com/\(repository)/updates/channels.json")!
    static let indexLimit = 512 * 1024
    static let metadataLimit = 2 * 1024 * 1024
    /// One hundred releases with their assets are far larger than a single release.
    static let releaseListLimit = 8 * 1024 * 1024
    static let packageLimit: Int64 = 1024 * 1024 * 1024
    /// The only Mac package is Apple Silicon (docs/build-release.md): a release names exactly this package
    /// and this architecture set, so a Universal package is not an update this App can install.
    static let macArchitectures = ["arm64"]

    static func macPackageName(version: String) -> String {
        "KaneoPilot-\(version)-macos-arm64.dmg"
    }

    static func pageURL(tag: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!
    }

    static func assetURL(tag: String, name: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(name)")!
    }

    static func isTransportURLAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        switch url.host?.lowercased() {
        case "api.github.com":
            let releases = "/repos/\(repository)/releases"
            if url.path == releases + "/latest" { return url.query == nil }
            return url.path == releases && url.query == "per_page=100"
        case "raw.githubusercontent.com":
            // Only the exact index path on the updates branch; no other Raw or repository path.
            return url.path == "/\(repository)/updates/channels.json" && url.query == nil
        case "github.com":
            let prefix = "/\(repository)/releases/download/"
            guard url.path.hasPrefix(prefix), url.query == nil else { return false }
            let components = String(url.path.dropFirst(prefix.count)).split(separator: "/")
            guard components.count == 2, (try? SoftwareVersion(tag: String(components[0]))) != nil else { return false }
            // Only a release's manifest and its macOS package are ever fetched from the release page.
            let version = String(components[0].dropFirst()), file = String(components[1])
            return file == "manifest.json" || file == macPackageName(version: version)
        case "release-assets.githubusercontent.com":
            return url.path.hasPrefix("/github-production-release-asset/")
        case "objects.githubusercontent.com":
            return url.path.hasPrefix("/github-production-release-asset-")
        default:
            return false
        }
    }

    static func isHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    /// The source branch of a test build is display text only: 1–100 printable ASCII characters.
    static func isDisplayBranch(_ value: String?) -> Bool {
        guard let value, !value.isEmpty, value.utf8.count <= 100 else { return false }
        return value.utf8.allSatisfy { (32...126).contains($0) }
    }

    /// Folders the downloader creates directly inside the update cache are named `<tag>-<sha256>`.
    static func isPackageFolder(_ name: String) -> Bool {
        guard let dash = name.lastIndex(of: "-") else { return false }
        return isHex(String(name[name.index(after: dash)...]), length: 64)
            && (try? SoftwareVersion(tag: String(name[..<dash]))) != nil
    }
}

struct SoftwareRelease: Codable, Equatable, Sendable {
    let version: String
    let tag: String
    let sourceSHA: String
    let buildNumber: Int
    let name: String
    let size: Int64
    let sha256: String
    let signatureSHA256: String
    let downloadURL: URL
    let pageURL: URL
    let notes: String
    /// `"test"` or `"dev"` for a prerelease, nil for a stable release (and for older saved records).
    var channel: String?
    /// The source branch of a prerelease, for display only.
    var branch: String?

    var isTest: Bool { channel == "test" }
    var isDev: Bool { channel == "dev" }
    var isPrerelease: Bool { channel != nil }
    /// The channel the candidate itself belongs to, taken from the version grammar (validated on parse).
    var kind: SoftwareUpdateKind { (try? SoftwareVersion(version))?.kind ?? .stable }

    func packageURL(in cache: URL) -> URL {
        cache.appendingPathComponent("\(tag)-\(sha256)", isDirectory: true).appendingPathComponent(name)
    }

    func validate() throws {
        let parsed = try SoftwareVersion(version)
        guard tag == "v\(version)", name == SoftwareUpdateSource.macPackageName(version: version),
              size > 0, size <= SoftwareUpdateSource.packageLimit, buildNumber > 0,
              SoftwareUpdateSource.isHex(sourceSHA, length: 40),
              SoftwareUpdateSource.isHex(sha256, length: 64),
              SoftwareUpdateSource.isHex(signatureSHA256, length: 64),
              downloadURL == SoftwareUpdateSource.assetURL(tag: tag, name: name),
              pageURL == SoftwareUpdateSource.pageURL(tag: tag),
              hasConsistentChannel(parsed) else {
            throw SoftwareUpdateError.invalid("Release 安装包身份或下载来源不符合发布规则")
        }
    }

    /// Everything except the display-only notes. A publisher may change only the body of a tag (A2),
    /// and such a refresh must not throw away an already verified package.
    func hasSameIdentity(as other: SoftwareRelease) -> Bool {
        version == other.version && tag == other.tag && sourceSHA == other.sourceSHA
            && buildNumber == other.buildNumber && name == other.name && size == other.size
            && sha256 == other.sha256 && signatureSHA256 == other.signatureSHA256
            && downloadURL == other.downloadURL && pageURL == other.pageURL
            && channel == other.channel && branch == other.branch
    }

    /// A test build is marked as such, its build number is its B, and it names a display branch;
    /// a stable release carries neither field.
    private func hasConsistentChannel(_ parsed: SoftwareVersion) -> Bool {
        guard let serial = parsed.serial else { return channel == nil && branch == nil }
        return channel == parsed.kind.name && buildNumber == serial && SoftwareUpdateSource.isDisplayBranch(branch)
    }
}

private struct GitHubSoftwareRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let size: Int64
    }
    let tag_name: String
    let html_url: URL
    let draft: Bool
    let prerelease: Bool
    let body: String?
    let assets: [Asset]
}

/// An entry of the release list that cannot be decoded is skipped instead of failing the whole list.
private struct LossyGitHubSoftwareRelease: Decodable {
    let value: GitHubSoftwareRelease?
    init(from decoder: Decoder) throws { value = try? GitHubSoftwareRelease(from: decoder) }
}

private struct SoftwareManifest: Decodable {
    struct Artifact: Decodable {
        let platform: String
        let name: String
        let version: String
        let source_sha: String
        let build_number: Int
        let size: Int64
        let sha256: String
        let signature_sha256: String
        let signature_type: String
        let architectures: [String]
    }
    let version: String
    let tag: String
    let source_sha: String
    let build_number: Int
    let artifacts: [Artifact]
    // Present in test builds only; a stable manifest has no `channel`.
    let channel: String?
    let base_version: String?
    let branch: String?
}

enum SoftwareReleaseParser {
    /// `channel` admits the prereleases it follows; the default is the stable-only
    /// `/releases/latest` rule.
    static func manifestURL(releaseData: Data, channel: SoftwareUpdateChannel = .stable) throws -> URL {
        try manifestURL(release: decodeRelease(releaseData, channel: channel))
    }

    static func parse(releaseData: Data, manifestData: Data,
                      channel: SoftwareUpdateChannel = .stable) throws -> SoftwareRelease {
        try parse(release: decodeRelease(releaseData, channel: channel), manifestData: manifestData)
    }

    /// The tag of the newest prerelease the channel follows in a `GET /releases` answer, or nil.
    static func newestPrereleaseTag(listData: Data, channel: SoftwareUpdateChannel) throws -> String? {
        try newestPrereleaseRelease(listData: listData, channel: channel)?.tag_name
    }

    fileprivate static func manifestURL(release: GitHubSoftwareRelease) throws -> URL {
        let assets = release.assets.filter { $0.name == "manifest.json" }
        guard assets.count == 1, let asset = assets.first,
              asset.size > 0, asset.size <= Int64(SoftwareUpdateSource.metadataLimit),
              asset.browser_download_url == SoftwareUpdateSource.assetURL(tag: release.tag_name, name: "manifest.json") else {
            throw SoftwareUpdateError.invalid("Release 缺少唯一且来源正确的 manifest.json")
        }
        return asset.browser_download_url
    }

    fileprivate static func parse(release: GitHubSoftwareRelease, manifestData: Data) throws -> SoftwareRelease {
        guard manifestData.count <= SoftwareUpdateSource.metadataLimit else {
            throw SoftwareUpdateError.invalid("更新清单超过大小限制")
        }
        guard let parsed = identity(of: release) else {
            throw SoftwareUpdateError.invalid("Release 的标签、预发布标志或发布页不符合发布规则")
        }
        let manifest = try JSONDecoder().decode(SoftwareManifest.self, from: manifestData)
        let version = String(release.tag_name.dropFirst())
        let artifacts = manifest.artifacts.filter { $0.platform == "macos" }
        let packageName = SoftwareUpdateSource.macPackageName(version: version)
        let assets = release.assets.filter { $0.name == packageName }
        guard artifacts.count == 1, let artifact = artifacts.first,
              assets.count == 1, let asset = assets.first,
              manifest.tag == release.tag_name, manifest.version == version,
              artifact.version == manifest.version, artifact.source_sha == manifest.source_sha,
              artifact.build_number == manifest.build_number,
              artifact.name == packageName, asset.size == artifact.size,
              artifact.signature_type == "codedirectory-sha256",
              artifact.architectures == SoftwareUpdateSource.macArchitectures,
              hasConsistentChannel(manifest, version: parsed) else {
            throw SoftwareUpdateError.invalid("更新清单与 Release 的版本、平台或安装包身份不一致")
        }
        let result = SoftwareRelease(version: version, tag: release.tag_name,
            sourceSHA: manifest.source_sha.lowercased(), buildNumber: manifest.build_number,
            name: packageName, size: artifact.size, sha256: artifact.sha256.lowercased(),
            signatureSHA256: artifact.signature_sha256.lowercased(), downloadURL: asset.browser_download_url,
            pageURL: release.html_url, notes: String((release.body ?? "").prefix(16_384)),
            channel: parsed.isPrerelease ? parsed.kind.name : nil, branch: parsed.isPrerelease ? manifest.branch : nil)
        try result.validate()
        return result
    }

    /// The manifest's channel must agree with the tag form and GitHub's pre-release flag (checked by
    /// `identity(of:)`). A stable manifest has no `channel`; a test manifest names its channel, its base
    /// version, its Actions number as the build number and a display branch.
    private static func hasConsistentChannel(_ manifest: SoftwareManifest, version: SoftwareVersion) -> Bool {
        guard let serial = version.serial else { return manifest.channel == nil || manifest.channel == "stable" }
        return manifest.channel == version.kind.name && manifest.build_number == serial
            && manifest.base_version == "\(version.major).\(version.minor).\(version.patch)"
            && SoftwareUpdateSource.isDisplayBranch(manifest.branch)
    }

    /// The version of a release whose tag form, draft flag, pre-release flag and page agree: a stable tag
    /// is never a pre-release and a test tag always is. Anything else is not a release to offer.
    fileprivate static func identity(of release: GitHubSoftwareRelease) -> SoftwareVersion? {
        guard !release.draft, let version = try? SoftwareVersion(tag: release.tag_name),
              release.prerelease == version.isPrerelease,
              release.html_url == SoftwareUpdateSource.pageURL(tag: release.tag_name) else { return nil }
        return version
    }

    fileprivate static func decodeRelease(_ data: Data, channel: SoftwareUpdateChannel) throws -> GitHubSoftwareRelease {
        guard data.count <= SoftwareUpdateSource.metadataLimit else {
            throw SoftwareUpdateError.invalid("Release 元数据超过大小限制")
        }
        let release = try JSONDecoder().decode(GitHubSoftwareRelease.self, from: data)
        guard let version = identity(of: release), channel.allows(version.kind) else {
            throw SoftwareUpdateError.invalid("最新发布不是当前通道的有效版本")
        }
        return release
    }

    /// Published prereleases the channel follows, ranked by the shared ordering rather than by the list order.
    fileprivate static func newestPrereleaseRelease(listData: Data,
                                                     channel: SoftwareUpdateChannel) throws -> GitHubSoftwareRelease? {
        guard listData.count <= SoftwareUpdateSource.releaseListLimit else {
            throw SoftwareUpdateError.invalid("Release 列表超过大小限制")
        }
        let entries = try JSONDecoder().decode([LossyGitHubSoftwareRelease].self, from: listData)
        var best: (version: SoftwareVersion, release: GitHubSoftwareRelease)?
        for release in entries.compactMap({ $0.value }) {
            guard let version = identity(of: release), version.isPrerelease,
                  channel.allows(version.kind) else { continue }
            if let current = best, !(current.version < version) { continue }
            best = (version, release)
        }
        return best?.release
    }

    /// What a user who follows a prerelease channel should look at: the newer of the latest stable
    /// release and the newest prerelease the channel follows. Only the winner's manifest is read afterwards.
    fileprivate static func newest(stable: GitHubSoftwareRelease, listData: Data,
                                   channel: SoftwareUpdateChannel) throws -> GitHubSoftwareRelease {
        guard let prerelease = try newestPrereleaseRelease(listData: listData, channel: channel),
              let stableVersion = identity(of: stable), let prereleaseVersion = identity(of: prerelease),
              prereleaseVersion > stableVersion else { return stable }
        return prerelease
    }
}

// MARK: - Static update index (v1)

struct SoftwareUpdateIndexAsset: Sendable, Equatable {
    let name: String
    let downloadURL: URL
    let size: Int64
}

struct SoftwareUpdateIndexRelease: Sendable, Equatable {
    let tagName: String
    let pageURL: URL
    let body: String
    let assets: [SoftwareUpdateIndexAsset]
}

struct SoftwareUpdateIndexEntry: Sendable, Equatable {
    let sourceSHA: String
    let buildNumber: Int
    let manifestSHA256: String
    let release: SoftwareUpdateIndexRelease

    var manifestAsset: SoftwareUpdateIndexAsset? { release.assets.first { $0.name == "manifest.json" } }
}

/// The decoded and structurally validated v1 index (docs/build-release.md, "软件更新静态索引（v1）").
/// Unknown fields are ignored; an unknown `schema_version` is a named error and never a fallback.
struct SoftwareUpdateIndex: Sendable, Equatable {
    let stable: SoftwareUpdateIndexEntry?
    let dev: SoftwareUpdateIndexEntry?

    init(data: Data) throws {
        guard data.count <= SoftwareUpdateSource.indexLimit else {
            throw SoftwareUpdateError.invalid("更新索引超过 512 KiB")
        }
        let root = try IndexJSON.object(IndexJSON.parse(data), "更新索引")
        let schema = try IndexJSON.integer(root["schema_version"], "schema_version")
        guard schema == 1 else {
            throw SoftwareUpdateError.invalid("不支持的更新索引格式：schema_version=\(schema)")
        }
        let repository = try IndexJSON.string(root["repository"], "repository")
        guard repository == SoftwareUpdateSource.repository else {
            throw SoftwareUpdateError.invalid("更新索引的 repository 不是 \(SoftwareUpdateSource.repository)")
        }
        let generated = try IndexJSON.string(root["generated_at"], "generated_at")
        guard generated.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"#,
                              options: .regularExpression) != nil else {
            throw SoftwareUpdateError.invalid("generated_at 必须是 UTC RFC3339 时间")
        }
        // The exact shape is not enough: 2026-99-99T99:99:99Z must not pass. Round-trip the parse so
        // an invalid calendar date cannot be normalized into a different string and slip through.
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(secondsFromGMT: 0)
        guard let moment = iso.date(from: generated), iso.string(from: moment) == generated else {
            throw SoftwareUpdateError.invalid("generated_at 必须是有效的 UTC RFC3339 时间")
        }
        let channels = try IndexJSON.object(root["channels"], "channels")
        guard Set(channels.keys) == Set(["stable", "dev"]) else {
            throw SoftwareUpdateError.invalid("channels 必须恰含 stable 与 dev")
        }
        func channel(_ name: String) throws -> SoftwareUpdateIndexEntry? {
            guard let value = channels[name], !(value is NSNull) else { return nil }
            return try Self.entry(value, channel: name)
        }
        stable = try channel("stable")
        dev = try channel("dev")
        guard stable != nil || dev != nil else {
            throw SoftwareUpdateError.invalid("stable 与 dev 不能同时为 null")
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func entry(_ value: Any, channel: String) throws -> SoftwareUpdateIndexEntry {
        let object = try IndexJSON.object(value, channel + " 通道条目")
        let source = try IndexJSON.string(object["source_sha"], channel + " 通道的 source_sha")
        guard SoftwareUpdateSource.isHex(source, length: 40), source == source.lowercased() else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 source_sha 必须是 40 位小写十六进制")
        }
        let build = try IndexJSON.integer(object["build_number"], channel + " 通道的 build_number")
        guard build > 0 else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 build_number 必须是正整数")
        }
        let manifestSHA = try IndexJSON.string(object["manifest_sha256"], channel + " 通道的 manifest_sha256")
        guard SoftwareUpdateSource.isHex(manifestSHA, length: 64), manifestSHA == manifestSHA.lowercased() else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 manifest_sha256 必须是 64 位小写十六进制")
        }
        let releaseObject = try IndexJSON.object(object["release"], channel + " 通道的 release")
        let tag = try IndexJSON.string(releaseObject["tag_name"], channel + " 通道的 tag_name")
        let version: SoftwareVersion
        do { version = try SoftwareVersion(tag: tag) } catch {
            throw SoftwareUpdateError.invalid(channel + " 通道的标签不合规：\(tag)")
        }
        guard !version.isTest else {
            throw SoftwareUpdateError.invalid("更新索引不能包含 -test 候选")
        }
        let expectedKind: SoftwareUpdateKind = channel == "dev" ? .dev : .stable
        guard version.kind == expectedKind else {
            throw SoftwareUpdateError.invalid(channel + " 通道的标签形态与通道不一致")
        }
        let page = try IndexJSON.url(releaseObject["html_url"], channel + " 通道的 html_url")
        guard page == SoftwareUpdateSource.pageURL(tag: tag) else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 html_url 不是该标签的固定发布页")
        }
        let draft = try IndexJSON.bool(releaseObject["draft"], channel + " 通道的 draft")
        guard !draft else { throw SoftwareUpdateError.invalid("更新索引不能指向 draft") }
        let prerelease = try IndexJSON.bool(releaseObject["prerelease"], channel + " 通道的 prerelease")
        guard prerelease == (channel == "dev") else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 prerelease 与通道不一致")
        }
        let body = try IndexJSON.string(releaseObject["body"], channel + " 通道的 body")
        guard body.utf8.count <= 16_384 else {
            throw SoftwareUpdateError.invalid(channel + " 通道的 body 超过 16384 UTF-8 字节")
        }
        let values = try IndexJSON.array(releaseObject["assets"], channel + " 通道的 assets")
        guard values.count == 4 else {
            throw SoftwareUpdateError.invalid(channel + " 通道必须恰含四个资产")
        }
        var assets: [SoftwareUpdateIndexAsset] = []
        var names = Set<String>()
        for item in values {
            let asset = try IndexJSON.object(item, "资产")
            let name = try IndexJSON.string(asset["name"], "资产名称")
            guard names.insert(name).inserted else {
                throw SoftwareUpdateError.invalid("资产名称重复：\(name)")
            }
            let url = try IndexJSON.url(asset["browser_download_url"], "资产 URL")
            let size = try IndexJSON.integer(asset["size"], "资产大小")
            guard size > 0 else { throw SoftwareUpdateError.invalid("资产大小必须是正整数：\(name)") }
            guard url == SoftwareUpdateSource.assetURL(tag: tag, name: name) else {
                throw SoftwareUpdateError.invalid("资产 URL 必须由标签按固定规则推导：\(name)")
            }
            assets.append(SoftwareUpdateIndexAsset(name: name, downloadURL: url, size: Int64(size)))
        }
        let versionText = tag.dropFirst()
        let expected: Set<String> = ["KaneoPilot-\(versionText)-android.apk",
                                     "KaneoPilot-\(versionText)-macos-arm64.dmg",
                                     "manifest.json", "SHA256SUMS"]
        guard Set(assets.map(\.name)) == expected else {
            throw SoftwareUpdateError.invalid("资产集合必须是 APK、arm64 DMG、manifest.json 与 SHA256SUMS")
        }
        return SoftwareUpdateIndexEntry(sourceSHA: source, buildNumber: build, manifestSHA256: manifestSHA,
            release: SoftwareUpdateIndexRelease(tagName: tag, pageURL: page, body: body, assets: assets))
    }
}

/// Strict JSON access for the index: booleans, integers and URLs are checked by exact type.
private enum IndexJSON {
    static func parse(_ data: Data) throws -> Any {
        do { return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw SoftwareUpdateError.invalid("更新索引不是有效 JSON") }
    }

    static func object(_ value: Any?, _ label: String) throws -> [String: Any] {
        guard let object = value as? [String: Any] else {
            throw SoftwareUpdateError.invalid(label + " 必须是对象")
        }
        return object
    }

    static func string(_ value: Any?, _ label: String) throws -> String {
        guard let text = value as? String else {
            throw SoftwareUpdateError.invalid(label + " 必须是字符串")
        }
        return text
    }

    static func bool(_ value: Any?, _ label: String) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() else {
            throw SoftwareUpdateError.invalid(label + " 必须是布尔值")
        }
        return number.boolValue
    }

    static func integer(_ value: Any?, _ label: String) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else {
            throw SoftwareUpdateError.invalid(label + " 必须是整数")
        }
        let objcType = String(cString: number.objCType)
        guard objcType != "d", objcType != "f", let parsed = Int(number.stringValue),
              String(parsed) == number.stringValue else {
            throw SoftwareUpdateError.invalid(label + " 必须是整数")
        }
        return parsed
    }

    static func array(_ value: Any?, _ label: String) throws -> [Any] {
        guard let array = value as? [Any] else {
            throw SoftwareUpdateError.invalid(label + " 必须是数组")
        }
        return array
    }

    static func url(_ value: Any?, _ label: String) throws -> URL {
        let text = try string(value, label)
        guard let url = URL(string: text), url.scheme == "https" else {
            throw SoftwareUpdateError.invalid(label + " 必须是 HTTPS URL")
        }
        return url
    }
}

extension SoftwareReleaseParser {
    /// The validated index entry as the same release snapshot the API path parses, so the client keeps
    /// one version/asset identity rule. Only the winning candidate's manifest is read.
    static func parse(indexEntry: SoftwareUpdateIndexEntry, manifestData: Data) throws -> SoftwareRelease {
        let snapshot = GitHubSoftwareRelease(
            tag_name: indexEntry.release.tagName,
            html_url: indexEntry.release.pageURL,
            draft: false,
            prerelease: indexEntry.release.tagName.contains("-dev."),
            body: indexEntry.release.body,
            assets: indexEntry.release.assets.map {
                GitHubSoftwareRelease.Asset(name: $0.name, browser_download_url: $0.downloadURL, size: $0.size)
            })
        return try parse(release: snapshot, manifestData: manifestData)
    }
}

protocol SoftwareUpdateTransport: Sendable {
    func data(from url: URL, maximumSize: Int) async throws -> Data
    func download(from url: URL, to destination: URL, expectedSize: Int64,
                  progress: @escaping @Sendable (Double) -> Void) async throws
}

private final class RedirectRejection: @unchecked Sendable {
    private let lock = NSLock()
    private var rejected = false

    func reject() { lock.lock(); rejected = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return rejected }
}

class SoftwareUpdateRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let rejection = RedirectRejection()
    var wasRejected: Bool { rejection.value }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, SoftwareUpdateSource.isTransportURLAllowed(url) else {
            rejection.reject()
            completionHandler(nil); return
        }
        var clean = request
        clean.setValue(nil, forHTTPHeaderField: "Authorization")
        clean.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(clean)
    }

    static func configuration() -> URLSessionConfiguration {
        let result = URLSessionConfiguration.ephemeral
        result.httpShouldSetCookies = false
        result.httpCookieStorage = nil
        result.urlCredentialStorage = nil
        result.requestCachePolicy = .reloadIgnoringLocalCacheData
        result.timeoutIntervalForRequest = 60
        result.timeoutIntervalForResource = 30 * 60
        return result
    }

    static func checkResponse(_ response: URLResponse?) throws {
        guard let http = response as? HTTPURLResponse,
              let url = http.url, SoftwareUpdateSource.isTransportURLAllowed(url),
              http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode
            throw SoftwareUpdateError.transport(status.map { "GitHub 更新请求失败（HTTP \($0)），请稍后重试" }
                ?? "GitHub 更新响应无效，请稍后重试")
        }
    }
}

/// URLSession's download task streams to disk, so package size never becomes memory usage.
private final class SoftwarePackageDownload: SoftwareUpdateRedirectDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destination: URL
    private let expectedSize: Int64
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var cancelled = false
    private var resultError: Error?
    private var moved = false

    init(destination: URL, expectedSize: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination; self.expectedSize = expectedSize; self.progress = progress
    }

    func run(url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = continuation
                let session = URLSession(configuration: Self.configuration(), delegate: self, delegateQueue: nil)
                self.session = session
                var request = URLRequest(url: url)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                request.setValue("KaneoPilot-Updater", forHTTPHeaderField: "User-Agent")
                let task = session.downloadTask(with: request)
                self.task = task
                let shouldCancel = cancelled
                lock.unlock()
                task.resume()
                if shouldCancel { task.cancel() }
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true
            let task = self.task
            self.lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedSize || totalBytesExpectedToWrite > expectedSize {
            resultError = SoftwareUpdateError.invalid("安装包超过清单声明的大小")
            downloadTask.cancel()
        } else {
            progress(min(1, Double(totalBytesWritten) / Double(expectedSize)))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            try Self.checkResponse(downloadTask.response)
            let size = try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber
            guard size?.int64Value == expectedSize else {
                throw SoftwareUpdateError.invalid("安装包下载不完整，字节数与清单不一致")
            }
            try FileManager.default.moveItem(at: location, to: destination)
            moved = true
        } catch { resultError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil; self.task = nil; self.session = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let failure = resultError ?? error {
            continuation?.resume(throwing: failure)
        } else if moved {
            continuation?.resume()
        } else {
            continuation?.resume(throwing: SoftwareUpdateError.transport("安装包未能保存，请重新下载"))
        }
    }
}

/// One read-only observation of a real transport request; hosts/statuses only, never headers or query strings.
struct SoftwareUpdateRequestObservation: Sendable {
    let url: URL
    let status: Int?
    let error: String?
}

struct GitHubSoftwareUpdateTransport: SoftwareUpdateTransport {
    /// The live-check probe uses this to record every request without touching the request itself.
    let observer: (@Sendable (SoftwareUpdateRequestObservation) -> Void)?
    /// Tests inject a stub URLProtocol; production keeps the hardened ephemeral configuration.
    let sessionConfiguration: @Sendable () -> URLSessionConfiguration

    init(observer: (@Sendable (SoftwareUpdateRequestObservation) -> Void)? = nil,
         sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = {
             SoftwareUpdateRedirectDelegate.configuration()
         }) {
        self.observer = observer
        self.sessionConfiguration = sessionConfiguration
    }

    func data(from url: URL, maximumSize: Int) async throws -> Data {
        guard SoftwareUpdateSource.isTransportURLAllowed(url) else {
            throw SoftwareUpdateError.invalid("拒绝访问非 GitHub 发布来源")
        }
        let delegate = SoftwareUpdateRedirectDelegate()
        let session = URLSession(configuration: sessionConfiguration(), delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("KaneoPilot-Updater", forHTTPHeaderField: "User-Agent")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, let finalURL = http.url,
                  SoftwareUpdateSource.isTransportURLAllowed(finalURL) else {
                observer?(SoftwareUpdateRequestObservation(url: url, status: nil, error: "响应来源不在传输白名单"))
                throw SoftwareUpdateError.invalid("更新响应来源不在传输白名单")
            }
            // A rejected redirect can surface as the 3xx response itself; report the source error, not HTTP 302.
            // This must depend on the delegate, not on the status: every 200/403/500 would otherwise be
            // misclassified as a redirect failure before its body is read.
            if delegate.wasRejected {
                observer?(SoftwareUpdateRequestObservation(url: url, status: nil, error: "重定向不符合传输白名单"))
                throw SoftwareUpdateError.invalid("更新来源重定向不符合白名单")
            }
            if http.statusCode != 200 {
                // At most 4 KiB of an error body, only to recognise GitHub's explicit rate-limit JSON.
                var body = Data()
                do {
                    for try await byte in bytes {
                        if body.count >= 4 * 1024 { break }
                        body.append(byte)
                    }
                } catch { }
                observer?(SoftwareUpdateRequestObservation(url: url, status: http.statusCode, error: "HTTP \(http.statusCode)"))
                if let failure = Self.responseError(status: http.statusCode, headers: Self.filteredHeaders(http),
                                                    body: String(decoding: body, as: UTF8.self),
                                                    redirectRejected: false) {
                    throw failure
                }
            }
            guard http.expectedContentLength <= Int64(maximumSize) else {
                observer?(SoftwareUpdateRequestObservation(url: url, status: 200, error: "响应超过大小限制"))
                throw SoftwareUpdateError.invalid("更新元数据超过大小限制")
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumSize else {
                    observer?(SoftwareUpdateRequestObservation(url: url, status: 200, error: "响应超过大小限制"))
                    throw SoftwareUpdateError.invalid("更新元数据超过大小限制")
                }
                data.append(byte)
            }
            observer?(SoftwareUpdateRequestObservation(url: url, status: 200, error: nil))
            return data
        } catch {
            if let failure = error as? SoftwareUpdateError { throw failure }
            if let urlError = error as? URLError {
                let mapped = Self.mappedURLError(urlError, redirectRejected: delegate.wasRejected)
                if delegate.wasRejected {
                    observer?(SoftwareUpdateRequestObservation(url: url, status: nil, error: "重定向不符合传输白名单"))
                } else if let updateError = mapped as? SoftwareUpdateError {
                    switch updateError {
                    case .invalid:
                        observer?(SoftwareUpdateRequestObservation(url: url, status: nil, error: "证书校验失败"))
                    case .network(let code):
                        observer?(SoftwareUpdateRequestObservation(url: url, status: nil,
                                                                   error: "网络错误 \(code.rawValue)"))
                    default:
                        break
                    }
                }
                throw mapped
            }
            observer?(SoftwareUpdateRequestObservation(url: url, status: nil, error: "网络请求失败"))
            throw error
        }
    }

    /// The pure response classification shared by production and tests: a rejected redirect wins over
    /// the 3xx status, so the UI names the source rule instead of "HTTP 302".
    static func responseError(status: Int, headers: [String: String], body: String,
                              redirectRejected: Bool) -> SoftwareUpdateError? {
        if redirectRejected { return .invalid("更新来源重定向不符合白名单") }
        guard status != 200 else { return nil }
        return .http(status: status, headers: headers, body: body)
    }

    /// The pure URLError -> transport-error mapping shared by production and tests.
    static func mappedURLError(_ error: URLError, redirectRejected: Bool) -> Error {
        if redirectRejected { return SoftwareUpdateError.invalid("更新来源重定向不符合白名单") }
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired,
             .secureConnectionFailed:
            return SoftwareUpdateError.invalid("更新来源证书校验失败")
        default:
            return SoftwareUpdateError.network(error.code)
        }
    }

    static func filteredHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            let name = String(describing: key).lowercased()
            if ["retry-after", "x-ratelimit-remaining", "x-ratelimit-reset", "date"].contains(name) {
                result[name] = String(describing: value)
            }
        }
        return result
    }

    func download(from url: URL, to destination: URL, expectedSize: Int64,
                  progress: @escaping @Sendable (Double) -> Void) async throws {
        guard SoftwareUpdateSource.isTransportURLAllowed(url), expectedSize > 0,
              expectedSize <= SoftwareUpdateSource.packageLimit else {
            throw SoftwareUpdateError.invalid("安装包来源或大小不符合发布规则")
        }
        try await SoftwarePackageDownload(destination: destination, expectedSize: expectedSize, progress: progress).run(url: url)
    }
}

enum SoftwareUpdateSourceKind: String, Sendable {
    case index, api
}

struct SoftwareUpdateCheckRequest: Sendable {
    let channel: SoftwareUpdateChannel
    let installed: SoftwareVersion
    let apiNotBefore: Date?

    init(channel: SoftwareUpdateChannel, installed: SoftwareVersion, apiNotBefore: Date? = nil) {
        self.channel = channel; self.installed = installed; self.apiNotBefore = apiNotBefore
    }
}

struct SoftwareUpdateCheckResult: Sendable {
    let candidate: SoftwareRelease?
    let source: SoftwareUpdateSourceKind
}

/// A check failure split into per-source diagnostics. Only a transport-confirmed limit carries a recovery time.
struct SoftwareUpdateCheckFailure: Error, LocalizedError, Sendable {
    enum Source: String, Sendable { case index, api, manifest }
    enum Kind: Sendable, Equatable { case rateLimited, secondaryRateLimit, accessDenied, unavailable, invalid }

    struct Part: Sendable {
        let source: Source
        let kind: Kind
        let status: Int?
        let notBefore: Date?
        let detail: String
        let allowsFallback: Bool
    }

    let primary: Part
    let fallback: Part?
    /// Recovery of api.github.com: an API rate limit, or an index failure that skipped the cooled-down API.
    let apiNotBefore: Date?
    let skippedFallback: Bool

    var errorDescription: String? { primary.detail }

    var sourceDiagnostics: [String] {
        var parts: [Part] = [primary]
        if let fallback { parts.append(fallback) }
        return parts.map { part in
            let label: String
            switch part.source {
            case .index: label = "静态索引"
            case .api: label = "GitHub API"
            case .manifest: label = "更新清单"
            }
            return label + "：" + part.detail
        }
    }
}

private extension SoftwareUpdateCheckFailure.Part {
    func asPrimary() -> SoftwareUpdateCheckFailure {
        SoftwareUpdateCheckFailure(primary: self, fallback: nil, apiNotBefore: nil, skippedFallback: false)
    }
}

protocol SoftwareUpdateServing: Sendable {
    /// One check of the static index with at most one fixed-API fallback. `candidate` is nil when the
    /// channel has no release newer than the installed version; `source` names the metadata used.
    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult
    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

extension SoftwareUpdateServing {
    func latestUpdate(channel: SoftwareUpdateChannel, newerThan installed: SoftwareVersion,
                      apiNotBefore: Date? = nil) async throws -> SoftwareRelease? {
        try await check(SoftwareUpdateCheckRequest(channel: channel, installed: installed,
                                                   apiNotBefore: apiNotBefore)).candidate
    }
}

struct GitHubSoftwareUpdateService: SoftwareUpdateServing {
    let transport: any SoftwareUpdateTransport
    private let now: @Sendable () -> Date

    init(transport: any SoftwareUpdateTransport = GitHubSoftwareUpdateTransport(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.now = now
    }

    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        do {
            let data = try await transport.data(from: SoftwareUpdateSource.updateIndexURL,
                                                maximumSize: SoftwareUpdateSource.indexLimit)
            let index = try SoftwareUpdateIndex(data: data)
            return SoftwareUpdateCheckResult(candidate: try await indexedCandidate(index, request), source: .index)
        } catch {
            try throwIfCancelled(error)
            if let failure = error as? SoftwareUpdateCheckFailure { throw failure }
            let failure = classify(error, source: .index)
            guard failure.allowsFallback else { throw failure.asPrimary() }
            if let blocked = request.apiNotBefore, now() < blocked {
                throw SoftwareUpdateCheckFailure(primary: failure, fallback: nil,
                                                 apiNotBefore: blocked, skippedFallback: true)
            }
            do {
                let candidate = try await apiCandidate(request)
                return SoftwareUpdateCheckResult(candidate: candidate, source: .api)
            } catch {
                try throwIfCancelled(error)
                if let failure = error as? SoftwareUpdateCheckFailure { throw failure }
                let apiFailure = classify(error, source: .api)
                // A transport-confirmed limit pauses api.github.com for 15 minutes when the server gave
                // no usable time; the UI still says "稍后重试" because no valid time exists.
                let apiCooldown = (apiFailure.kind == .rateLimited || apiFailure.kind == .secondaryRateLimit)
                    ? (apiFailure.notBefore ?? now().addingTimeInterval(15 * 60))
                    : nil
                throw SoftwareUpdateCheckFailure(primary: failure, fallback: apiFailure,
                                                 apiNotBefore: apiCooldown, skippedFallback: false)
            }
        }
    }

    /// The index already validated both entries; only the winning candidate's manifest is fetched and bound.
    private func indexedCandidate(_ index: SoftwareUpdateIndex,
                                  _ request: SoftwareUpdateCheckRequest) async throws -> SoftwareRelease? {
        let entries: [SoftwareUpdateIndexEntry]
        switch request.channel {
        case .stable: entries = [index.stable].compactMap { $0 }
        case .dev: entries = [index.stable, index.dev].compactMap { $0 }
        }
        let ranked = entries.compactMap { entry -> (SoftwareVersion, SoftwareUpdateIndexEntry)? in
            guard let version = try? SoftwareVersion(tag: entry.release.tagName) else { return nil }
            return (version, entry)
        }
        guard let (version, entry) = ranked.max(by: { $0.0 < $1.0 }) else { return nil }
        guard version > request.installed else { return nil }
        guard request.channel.allows(version.kind) else {
            throw SoftwareUpdateError.invalid("当前更新通道不会收到该版本的更新")
        }
        guard let asset = entry.manifestAsset else {
            throw manifestFailure(SoftwareUpdateError.invalid("索引缺少 manifest.json"),
                                  detail: "更新清单不可验证")
        }
        let data: Data
        do {
            data = try await transport.data(from: asset.downloadURL,
                                            maximumSize: SoftwareUpdateSource.metadataLimit)
        } catch {
            try throwIfCancelled(error)
            throw manifestFailure(error, detail: "胜出候选的更新清单不可验证")
        }
        guard Int64(data.count) == asset.size else {
            throw manifestFailure(SoftwareUpdateError.invalid("清单大小不符"),
                                  detail: "更新清单大小与索引不一致")
        }
        guard SoftwareUpdateIndex.sha256(data) == entry.manifestSHA256 else {
            throw manifestFailure(SoftwareUpdateError.invalid("清单摘要不符"),
                                  detail: "更新清单摘要与索引不一致")
        }
        let release: SoftwareRelease
        do {
            release = try SoftwareReleaseParser.parse(indexEntry: entry, manifestData: data)
        } catch {
            throw manifestFailure(error, detail: "更新清单与索引身份不一致")
        }
        guard release.sourceSHA == entry.sourceSHA, release.buildNumber == entry.buildNumber else {
            throw manifestFailure(SoftwareUpdateError.invalid("清单身份不符"),
                                  detail: "更新清单的源码或构建号与索引不一致")
        }
        return release
    }

    /// The original fixed-API path, used at most once and only for a fallback-eligible index failure.
    private func apiCandidate(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareRelease? {
        let stableData = try await transport.data(from: SoftwareUpdateSource.latestURL,
                                                  maximumSize: SoftwareUpdateSource.metadataLimit)
        let stable = try SoftwareReleaseParser.decodeRelease(stableData, channel: .stable)
        let winner: GitHubSoftwareRelease
        if request.channel == .stable {
            winner = stable
        } else {
            let listData = try await transport.data(from: SoftwareUpdateSource.releaseListURL,
                                                    maximumSize: SoftwareUpdateSource.releaseListLimit)
            winner = try SoftwareReleaseParser.newest(stable: stable, listData: listData, channel: request.channel)
        }
        guard let version = SoftwareReleaseParser.identity(of: winner), version > request.installed else { return nil }
        let manifestURL = try SoftwareReleaseParser.manifestURL(release: winner)
        let manifestData: Data
        do {
            manifestData = try await transport.data(from: manifestURL,
                                                    maximumSize: SoftwareUpdateSource.metadataLimit)
        } catch {
            try throwIfCancelled(error)
            throw manifestFailure(error, detail: "胜出候选的更新清单不可验证")
        }
        do {
            return try SoftwareReleaseParser.parse(release: winner, manifestData: manifestData)
        } catch {
            throw manifestFailure(error, detail: "更新清单与 Release 身份不一致")
        }
    }

    private func manifestFailure(_ error: Error, detail: String) -> SoftwareUpdateCheckFailure {
        var status: Int?
        if let updateError = error as? SoftwareUpdateError {
            switch updateError {
            case .http(let code, _, _): status = code
            default: break
            }
        }
        return SoftwareUpdateCheckFailure(
            primary: .init(source: .manifest, kind: .invalid, status: status, notBefore: nil,
                           detail: detail, allowsFallback: false),
            fallback: nil, apiNotBefore: nil, skippedFallback: false)
    }

    private func throwIfCancelled(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        }
    }

    private func classify(_ error: Error, source: SoftwareUpdateCheckFailure.Source) -> SoftwareUpdateCheckFailure.Part {
        guard let updateError = error as? SoftwareUpdateError else {
            return .init(source: source, kind: .unavailable, status: nil, notBefore: nil,
                         detail: "更新来源暂不可用", allowsFallback: true)
        }
        switch updateError {
        case .http(let status, let headers, let body):
            let result = Self.classifyHTTP(status: status, headers: headers, body: body, now: now())
            return .init(source: source, kind: result.kind, status: status, notBefore: result.notBefore,
                         detail: result.detail, allowsFallback: Self.statusAllowsFallback(status))
        case .invalid(let message):
            return .init(source: source, kind: .invalid, status: nil, notBefore: nil,
                         detail: message, allowsFallback: false)
        case .network(_):
            return .init(source: source, kind: .unavailable, status: nil, notBefore: nil,
                         detail: "更新来源暂时无法连接", allowsFallback: true)
        case .installation(_):
            return .init(source: source, kind: .invalid, status: nil, notBefore: nil,
                         detail: "更新检查失败", allowsFallback: false)
        case .transport(_):
            return .init(source: source, kind: .unavailable, status: nil, notBefore: nil,
                         detail: "更新来源暂不可用", allowsFallback: true)
        }
    }

    private struct HTTPClassification {
        let kind: SoftwareUpdateCheckFailure.Kind
        let notBefore: Date?
        let detail: String
    }

    private static func classifyHTTP(status: Int, headers: [String: String], body: String,
                                     now: Date) -> HTTPClassification {
        let lowered = body.lowercased()
        let remaining = headers["x-ratelimit-remaining"]
        let primary = status == 403 && (remaining == "0" || lowered.contains("api rate limit exceeded"))
        let secondary = status == 429
            || (status == 403 && (lowered.contains("secondary rate limit") || headers["retry-after"] != nil))
        if primary {
            return HTTPClassification(kind: .rateLimited,
                                      notBefore: recoveryTime(headers: headers, now: now, useReset: true),
                                      detail: "GitHub API 请求额度已用完")
        }
        if secondary {
            return HTTPClassification(kind: .secondaryRateLimit,
                                      notBefore: recoveryTime(headers: headers, now: now, useReset: false),
                                      detail: "GitHub 请求受到临时限流")
        }
        if status == 403 {
            return HTTPClassification(kind: .accessDenied, notBefore: nil, detail: "更新来源拒绝访问（HTTP 403）")
        }
        if status == 404 {
            return HTTPClassification(kind: .unavailable, notBefore: nil, detail: "更新来源未找到（HTTP 404）")
        }
        return HTTPClassification(kind: .unavailable, notBefore: nil, detail: "更新来源暂不可用（HTTP \(status)）")
    }

    private static func statusAllowsFallback(_ status: Int) -> Bool {
        status == 403 || status == 404 || status == 408 || status == 410 || status == 429
            || (500...599).contains(status)
    }

    /// The later of the server-provided limits, padded by five seconds and clamped to 60 s…24 h.
    /// Missing, invalid or expired values return nil (the UI then says "稍后重试").
    private static func recoveryTime(headers: [String: String], now: Date, useReset: Bool) -> Date? {
        let server = headers["date"].flatMap(httpDate)
        let offset = server.map { $0.timeIntervalSince(now) } ?? 0
        var candidates: [Date] = []
        if useReset, let reset = headers["x-ratelimit-reset"], let seconds = Double(reset),
           seconds > 0, seconds < 4_102_444_800 {
            let date = Date(timeIntervalSince1970: seconds).addingTimeInterval(offset)
            if date > now { candidates.append(date) }
        }
        if let retry = headers["retry-after"] {
            if let seconds = Double(retry), seconds >= 0, seconds <= 7 * 24 * 3600 {
                candidates.append(now.addingTimeInterval(seconds))
            } else if let date = httpDate(retry) {
                let corrected = date.addingTimeInterval(offset)
                if corrected > now { candidates.append(corrected) }
            }
        }
        guard let latest = candidates.max() else { return nil }
        return min(max(latest.addingTimeInterval(5), now.addingTimeInterval(60)), now.addingTimeInterval(24 * 3600))
    }

    private static func httpDate(_ text: String) -> Date? {
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try release.validate()
        let fm = FileManager.default
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let destination = release.packageURL(in: cacheDirectory)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: destination.path) {
            if (try? await Self.verifyPackage(at: destination, release: release)) != nil { return destination }
            try fm.removeItem(at: destination)
        }
        let partial = cacheDirectory.appendingPathComponent("download-\(UUID().uuidString).partial")
        defer { try? fm.removeItem(at: partial) }
        try await transport.download(from: release.downloadURL, to: partial, expectedSize: release.size, progress: progress)
        try Task.checkCancellation()
        try await Self.verifyPackage(at: partial, release: release)
        try fm.moveItem(at: partial, to: destination)
        return destination
    }

    static func verifyPackage(at url: URL, release: SoftwareRelease) async throws {
        try await Task.detached(priority: .utility) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.int64Value == release.size else {
                throw SoftwareUpdateError.invalid("安装包文件类型或大小不符合清单")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == release.sha256 else { throw SoftwareUpdateError.invalid("安装包 SHA256 校验失败，请重新下载") }
        }.value
    }
}
