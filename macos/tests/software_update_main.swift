import Foundation
import CryptoKit

private let packageBytes = Data("verified package fixture".utf8)
private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// A stable release, or a prerelease when `version` ends in `-test.B`/`-dev.B` (then `build` equals B).
private func fixtureRelease(version: String = "0.2.0", bytes: Data = packageBytes,
                            build: Int = 10, branch: String = "feat/update-channel") -> SoftwareRelease {
    let tag = "v\(version)", name = SoftwareUpdateSource.macPackageName(version: version)
    let kind: SoftwareUpdateKind = version.contains("-test.") ? .test : (version.contains("-dev.") ? .dev : .stable)
    return SoftwareRelease(version: version, tag: tag, sourceSHA: String(repeating: "a", count: 40),
        buildNumber: build, name: name, size: Int64(bytes.count), sha256: hash(bytes),
        signatureSHA256: String(repeating: "b", count: 64),
        downloadURL: SoftwareUpdateSource.assetURL(tag: tag, name: name),
        pageURL: SoftwareUpdateSource.pageURL(tag: tag), notes: "修复与更新说明",
        channel: kind == .stable ? nil : kind.name, branch: kind == .stable ? nil : branch)
}

private func fixtureObjects(_ release: SoftwareRelease) -> ([String: Any], [String: Any]) {
    let github: [String: Any] = ["tag_name": release.tag, "html_url": release.pageURL.absoluteString,
        "draft": false, "prerelease": release.isPrerelease, "body": release.notes,
        "assets": [
            ["name": "manifest.json", "size": 1000,
             "browser_download_url": SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json").absoluteString],
            ["name": release.name, "size": release.size, "browser_download_url": release.downloadURL.absoluteString]]]
    let artifact: [String: Any] = ["platform": "macos", "name": release.name, "version": release.version,
        "source_sha": release.sourceSHA, "build_number": release.buildNumber, "size": release.size,
        "sha256": release.sha256, "signature_sha256": release.signatureSHA256,
        "signature_type": "codedirectory-sha256", "architectures": SoftwareUpdateSource.macArchitectures]
    var manifest: [String: Any] = ["version": release.version, "tag": release.tag,
        "source_sha": release.sourceSHA, "build_number": release.buildNumber,
        "artifacts": [artifact], "macos_requirements": "macOS 14+"]
    if release.isPrerelease {
        manifest["channel"] = release.channel ?? ""
        manifest["base_version"] = release.version.components(separatedBy: "-")[0]
        manifest["branch"] = release.branch ?? ""
    }
    return (github, manifest)
}

/// The same release with other channel fields, to prove that a cached or parsed record must be consistent.
private func rebuilt(_ release: SoftwareRelease, buildNumber: Int? = nil,
                     channel: String?, branch: String?) -> SoftwareRelease {
    SoftwareRelease(version: release.version, tag: release.tag, sourceSHA: release.sourceSHA,
        buildNumber: buildNumber ?? release.buildNumber, name: release.name, size: release.size,
        sha256: release.sha256, signatureSHA256: release.signatureSHA256, downloadURL: release.downloadURL,
        pageURL: release.pageURL, notes: release.notes, channel: channel, branch: branch)
}

/// The shared version vectors (scripts/tests/fixtures/update-version-vectors.json), also read by the
/// Python and Android tests, so the three implementations cannot drift apart.
private func loadVersionVectors() throws -> [String: Any] {
    guard let path = ProcessInfo.processInfo.environment["KANPILOT_UPDATE_VECTORS"], path.hasPrefix("/") else {
        throw SoftwareUpdateError.invalid("缺少 KANPILOT_UPDATE_VECTORS（共享版本向量文件的绝对路径）")
    }
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
    guard let vectors = object as? [String: Any], vectors["schema"] as? Int == 1 else {
        throw SoftwareUpdateError.invalid("共享版本向量文件的格式不受支持")
    }
    return vectors
}

private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

/// A controllable clock: scheduling and recovery tests never wait for real time.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

/// Test convenience for checks against a fresh install; production code always passes a real installed version.
private extension SoftwareUpdateServing {
    func latest(channel: SoftwareUpdateChannel) async throws -> SoftwareRelease {
        let result = try await check(SoftwareUpdateCheckRequest(channel: channel,
                                                                installed: try SoftwareVersion("0.0.0")))
        guard let candidate = result.candidate else {
            throw SoftwareUpdateError.invalid("fixture expected a candidate")
        }
        return candidate
    }
}

/// Only the explicit live-download CLI uses the real GitHub transport.
/// Keep progress off stdout so the final evidence remains one JSON object.
private final class LiveDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPercent = -1

    func report(_ value: Double) {
        let percent = max(0, min(100, Int(value * 100)))
        lock.lock()
        guard percent != lastPercent else { lock.unlock(); return }
        lastPercent = percent
        FileHandle.standardError.write(Data("GitHub Release download: \(percent)%\n".utf8))
        lock.unlock()
    }
}

/// Collected request observations for --live-check; locked because the transport reports from its tasks.
private final class LiveCheckObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SoftwareUpdateRequestObservation] = []
    func append(_ observation: SoftwareUpdateRequestObservation) {
        lock.lock(); items.append(observation); lock.unlock()
    }
    var values: [SoftwareUpdateRequestObservation] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

private final class FixtureTransport: SoftwareUpdateTransport, @unchecked Sendable {
    let release: SoftwareRelease
    var bytes: Data
    var interrupts = false
    private(set) var requested: [URL] = []
    private(set) var downloads = 0
    init(release: SoftwareRelease = fixtureRelease(), bytes: Data = packageBytes) { self.release = release; self.bytes = bytes }
    func data(from url: URL, maximumSize: Int) async throws -> Data {
        // The static index is probed first; here it is unavailable so these fixtures exercise the API path.
        if url == SoftwareUpdateSource.updateIndexURL {
            throw SoftwareUpdateError.network(.timedOut)
        }
        requested.append(url)
        let objects = fixtureObjects(release)
        if url == SoftwareUpdateSource.latestURL { return try json(objects.0) }
        if url == SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json") { return try json(objects.1) }
        throw SoftwareUpdateError.invalid("unexpected metadata URL")
    }
    func download(from url: URL, to destination: URL, expectedSize: Int64,
                  progress: @escaping @Sendable (Double) -> Void) async throws {
        requested.append(url); downloads += 1
        guard url == release.downloadURL else { throw SoftwareUpdateError.invalid("download switched release identity") }
        try bytes.write(to: destination)
        progress(0.5)
        if interrupts { throw SoftwareUpdateError.transport("interrupted fixture") }
        progress(1)
    }
}

private final class FixtureService: SoftwareUpdateServing, @unchecked Sendable {
    var release: SoftwareRelease
    private(set) var checks = 0
    private(set) var downloads = 0
    var failure = false
    init(release: SoftwareRelease = fixtureRelease()) { self.release = release }
    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        checks += 1
        try await Task.sleep(nanoseconds: 20_000_000)
        if failure { throw SoftwareUpdateError.transport("offline fixture") }
        return SoftwareUpdateCheckResult(candidate: release, source: .api)
    }
    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        downloads += 1
        let url = release.packageURL(in: cacheDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try packageBytes.write(to: url)
        progress(1)
        return url
    }
}

private final class FixtureInstaller: SoftwareUpdateInstalling, @unchecked Sendable {
    private(set) var preparations = 0
    private(set) var launches = 0
    var failsLaunch = false
    var failsPrepare = false
    func prepare(release: SoftwareRelease, package: URL, target: URL, cache: URL) async throws -> PreparedSoftwareUpdate {
        preparations += 1
        if failsPrepare { throw SoftwareUpdateError.installation("prepare fixture failed") }
        let root = cache.appendingPathComponent("install-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return PreparedSoftwareUpdate(jobPath: root.appendingPathComponent("job.json").path,
            helperPath: root.appendingPathComponent("installer.py").path,
            pythonPath: "/usr/bin/true", version: release.version, backupPath: target.path + ".backup")
    }
    func launch(_ prepared: PreparedSoftwareUpdate, parentPID: Int32) async throws {
        launches += 1
        if failsLaunch { throw SoftwareUpdateError.installation("launch fixture failed") }
    }
}

/// The second request is held open so an old URLSession-style callback can arrive during retry.
private actor DelayedProgressService: SoftwareUpdateServing {
    let release = fixtureRelease()
    var callbacks: [@Sendable (Double) -> Void] = []
    var held: CheckedContinuation<Void, Never>?
    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        SoftwareUpdateCheckResult(candidate: release, source: .api)
    }
    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        callbacks.append(progress)
        if callbacks.count > 1 { await withCheckedContinuation { held = $0 } }
        let package = release.packageURL(in: cacheDirectory)
        try FileManager.default.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
        try packageBytes.write(to: package)
        progress(1)
        return package
    }
    func downloadCount() -> Int { callbacks.count }
    func emitOldProgress() { callbacks.first?(0.9) }
    func emitCurrentProgress() { callbacks.last?(0.25) }
    func finishRetry() { held?.resume(); held = nil }
}

// MARK: - Test channel (KP-U02)

/// Serves `/releases/latest`, `/releases?per_page=100` and the manifests of the releases it was given,
/// and records every request in order.
private final class ChannelTransport: SoftwareUpdateTransport, @unchecked Sendable {
    var latestObject: [String: Any]
    var listEntries: [Any]
    var manifests: [URL: Data] = [:]
    var failing: Set<URL> = []
    /// When set, the static index probe succeeds; otherwise it fails like an unreachable Raw host.
    var indexData: Data?
    private(set) var indexRequests = 0
    private(set) var requested: [URL] = []

    init(stable: SoftwareRelease, listed: [SoftwareRelease]) throws {
        latestObject = fixtureObjects(stable).0
        listEntries = listed.map { fixtureObjects($0).0 as Any }
        for release in [stable] + listed {
            manifests[SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json")] = try json(fixtureObjects(release).1)
        }
    }

    var apiRequests: Int { requested.filter { $0.host == "api.github.com" }.count }

    func data(from url: URL, maximumSize: Int) async throws -> Data {
        if url == SoftwareUpdateSource.updateIndexURL {
            indexRequests += 1
            if let indexData { return indexData }
            throw SoftwareUpdateError.network(.notConnectedToInternet)
        }
        requested.append(url)
        if failing.contains(url) { throw SoftwareUpdateError.transport("GitHub 更新请求失败（HTTP 403），请稍后重试") }
        let body: Data
        if url == SoftwareUpdateSource.latestURL {
            body = try json(latestObject)
        } else if url == SoftwareUpdateSource.releaseListURL {
            body = try JSONSerialization.data(withJSONObject: listEntries)
        } else if let manifest = manifests[url] {
            body = manifest
        } else {
            throw SoftwareUpdateError.invalid("unexpected metadata URL")
        }
        guard body.count <= maximumSize else { throw SoftwareUpdateError.invalid("更新元数据超过大小限制") }
        return body
    }

    func download(from url: URL, to destination: URL, expectedSize: Int64,
                  progress: @escaping @Sendable (Double) -> Void) async throws {
        throw SoftwareUpdateError.invalid("the channel transport never downloads packages")
    }
}

// MARK: - Apple Silicon package (KP-B01)

private func universalName(_ version: String) -> String { "KaneoPilot-\(version)-macos-universal.dmg" }

/// The release as the retired Universal scheme published it (`v0.2.0` and the test builds up to
/// `0.3.0-test.75`): the Universal package on the release page and in the manifest, with both architectures.
private func retiredUniversalObjects(_ release: SoftwareRelease) -> ([String: Any], [String: Any]) {
    let name = universalName(release.version)
    var (github, manifest) = fixtureObjects(release)
    var assets = github["assets"] as! [[String: Any]]
    assets[1]["name"] = name
    assets[1]["browser_download_url"] = SoftwareUpdateSource.assetURL(tag: release.tag, name: name).absoluteString
    github["assets"] = assets
    var artifacts = manifest["artifacts"] as! [[String: Any]]
    artifacts[0]["name"] = name
    artifacts[0]["architectures"] = ["arm64", "x86_64"]
    manifest["artifacts"] = artifacts
    return (github, manifest)
}

/// A saved update record of the retired scheme: the same release, named after the Universal package.
private func retiredUniversalRecord(_ release: SoftwareRelease) -> SoftwareRelease {
    let name = universalName(release.version)
    return SoftwareRelease(version: release.version, tag: release.tag, sourceSHA: release.sourceSHA,
        buildNumber: release.buildNumber, name: name, size: release.size, sha256: release.sha256,
        signatureSHA256: release.signatureSHA256,
        downloadURL: SoftwareUpdateSource.assetURL(tag: release.tag, name: name),
        pageURL: release.pageURL, notes: release.notes, channel: release.channel, branch: release.branch)
}

/// Makes `transport` serve `release` as a Universal release: as the latest stable release, or as the
/// entry `listIndex` of the release list.
private func serveRetired(_ release: SoftwareRelease, in transport: ChannelTransport, listIndex: Int? = nil) throws {
    let (github, manifest) = retiredUniversalObjects(release)
    if let listIndex { transport.listEntries[listIndex] = github } else { transport.latestObject = github }
    transport.manifests[SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json")] = try json(manifest)
}

/// Answers like the real service: with the channel off the stable release, with it on the newer of
/// the stable and the test release. `flags` records what each check asked for.
private final class ChannelService: SoftwareUpdateServing, @unchecked Sendable {
    var stable: SoftwareRelease
    var test: SoftwareRelease?
    private(set) var flags: [SoftwareUpdateChannel] = []
    private(set) var downloads = 0
    init(stable: SoftwareRelease, test: SoftwareRelease? = nil) { self.stable = stable; self.test = test }

    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        flags.append(request.channel)
        try await Task.sleep(nanoseconds: 20_000_000)
        guard request.channel.followsPrereleases, let test else {
            return SoftwareUpdateCheckResult(candidate: stable, source: .api)
        }
        let stableVersion = try SoftwareVersion(stable.version), testVersion = try SoftwareVersion(test.version)
        return SoftwareUpdateCheckResult(candidate: testVersion > stableVersion ? test : stable, source: .api)
    }

    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        downloads += 1
        let url = release.packageURL(in: cacheDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try packageBytes.write(to: url)
        progress(1)
        return url
    }
}

/// A download that never finishes by itself, so that closing the channel has something to cancel.
private actor HeldDownloadService: SoftwareUpdateServing {
    let release: SoftwareRelease
    private var started = false
    private var cancelled = false
    init(release: SoftwareRelease) { self.release = release }

    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        SoftwareUpdateCheckResult(candidate: release, source: .api)
    }

    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        started = true
        do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { cancelled = true; throw error }
        throw SoftwareUpdateError.transport("the held download was not cancelled")
    }

    func hasStarted() -> Bool { started }
    func wasCancelled() -> Bool { cancelled }
}

/// The first check is held open until `open()`, so that the channel can be switched while it runs.
private actor GatedService: SoftwareUpdateServing {
    let stable: SoftwareRelease
    let test: SoftwareRelease
    private var calls = 0
    private var gate: CheckedContinuation<Void, Never>?
    init(stable: SoftwareRelease, test: SoftwareRelease) { self.stable = stable; self.test = test }

    func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
        calls += 1
        if calls == 1 { await withCheckedContinuation { gate = $0 } }
        return SoftwareUpdateCheckResult(candidate: request.channel.followsPrereleases ? test : stable, source: .api)
    }

    func download(_ release: SoftwareRelease, cacheDirectory: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        throw SoftwareUpdateError.transport("the gated service never downloads")
    }

    func isWaiting() -> Bool { gate != nil }
    func callCount() -> Int { calls }
    func open() { gate?.resume(); gate = nil }
}

/// Preparation is held open until `open()`, so that the channel can be closed while the helper works.
private actor GatedInstaller: SoftwareUpdateInstalling {
    private var gate: CheckedContinuation<Void, Never>?

    func prepare(release: SoftwareRelease, package: URL, target: URL, cache: URL) async throws -> PreparedSoftwareUpdate {
        await withCheckedContinuation { gate = $0 }
        let root = cache.appendingPathComponent("install-gated", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return PreparedSoftwareUpdate(jobPath: root.appendingPathComponent("job.json").path,
            helperPath: root.appendingPathComponent("installer.py").path,
            pythonPath: "/usr/bin/true", version: release.version, backupPath: target.path + ".backup")
    }

    func launch(_ prepared: PreparedSoftwareUpdate, parentPID: Int32) async throws { }

    func isWaiting() -> Bool { gate != nil }
    func open() { gate?.resume(); gate = nil }
}

@main struct SoftwareUpdateFixtures {
    static var assertions = 0
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        if !value() { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
    }
    static func rejects(_ message: String, _ action: () throws -> Void) {
        do { try action(); check(false, message) } catch { assertions += 1 }
    }
    static func parserChecks() throws {
        let ten = try SoftwareVersion("0.2.10"), nine = try SoftwareVersion("0.2.9")
        check(ten > nine, "numeric version ordering")
        for invalid in ["v0.2.0", "01.2.0", "0.2", "0.2.0-rc.1", "0.2.0+1", "0.2.-1", "0.2.00", "0.٢.0"] {
            rejects("reject invalid stable version \(invalid)") { _ = try SoftwareVersion(invalid) }
        }
        let expected = fixtureRelease()
        let (release, manifest) = fixtureObjects(expected)
        let decoded = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(manifest))
        check(decoded == expected, "real manifest schema roundtrip")
        let manifestURL = try SoftwareReleaseParser.manifestURL(releaseData: json(release))
        check(manifestURL == SoftwareUpdateSource.assetURL(tag: expected.tag, name: "manifest.json"), "frozen manifest URL")
        for field in ["draft", "prerelease"] {
            var changed = release; changed[field] = true
            rejects("reject \(field)") { _ = try SoftwareReleaseParser.manifestURL(releaseData: json(changed)) }
        }
        for value in ["v0.2.0-rc.1", "v0.02.0", "0.2.0"] {
            var changed = release; changed["tag_name"] = value
            rejects("reject non-stable tag") { _ = try SoftwareReleaseParser.manifestURL(releaseData: json(changed)) }
        }
        var assets = release["assets"] as! [[String: Any]]
        var duplicate = release; duplicate["assets"] = assets + [assets[0]]
        rejects("duplicate manifest") { _ = try SoftwareReleaseParser.manifestURL(releaseData: json(duplicate)) }
        assets[0]["browser_download_url"] = "https://example.com/manifest.json"
        var foreign = release; foreign["assets"] = assets
        rejects("foreign manifest source") { _ = try SoftwareReleaseParser.manifestURL(releaseData: json(foreign)) }
        for (field, value) in [("version", "0.3.0"), ("source_sha", String(repeating: "c", count: 40))] {
            var changed = manifest; changed[field] = value
            rejects("manifest identity \(field)") { _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(changed)) }
        }
        for (field, value) in [("size", 0 as Any), ("sha256", "bad" as Any),
                               ("build_number", 11 as Any), ("signature_type", "certificate-sha256" as Any),
                               ("platform", "android" as Any)] {
            var changed = manifest
            var artifacts = changed["artifacts"] as! [[String: Any]]
            artifacts[0][field] = value; changed["artifacts"] = artifacts
            rejects("invalid artifact \(field)") { _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(changed)) }
        }
        var duplicatedArtifact = manifest
        duplicatedArtifact["artifacts"] = (manifest["artifacts"] as! [[String: Any]]) + (manifest["artifacts"] as! [[String: Any]])
        rejects("duplicate platform") { _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(duplicatedArtifact)) }
        var missing = release; missing["assets"] = Array((release["assets"] as! [[String: Any]]).prefix(1))
        rejects("missing package") { _ = try SoftwareReleaseParser.parse(releaseData: json(missing), manifestData: json(manifest)) }
        for allowed in [SoftwareUpdateSource.latestURL, SoftwareUpdateSource.updateIndexURL, expected.downloadURL,
                        URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1/file?token=public-signed-url")!] {
            check(SoftwareUpdateSource.isTransportURLAllowed(allowed), "allowed transport")
        }
        for forbidden in ["http://github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.2.0/file",
                          "https://github.com/other/repo/releases/download/v0.2.0/file",
                          "https://github.com/SakuraLoveSmile/KaneoPilot/releases/latest/download/file",
                          "https://example.com/file", "https://release-assets.githubusercontent.com/other/file",
                          "https://user:password@github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.2.0/file",
                          // The static index is one exact HTTPS Raw path; nothing around it is allowed.
                          "http://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json",
                          "https://raw.githubusercontent.com/other/repo/updates/channels.json",
                          "https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/main/channels.json",
                          "https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json?x=1",
                          "https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/index.json",
                          "https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/sub/channels.json",
                          "https://raw.githubusercontent.com:8443/SakuraLoveSmile/KaneoPilot/updates/channels.json",
                          "https://user:password@raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json"] {
            check(!SoftwareUpdateSource.isTransportURLAllowed(URL(string: forbidden)!), "forbidden redirect \(forbidden)")
        }

        // The release list and the files of a test build are on the whitelist, with nothing around them.
        let repository = "https://github.com/SakuraLoveSmile/KaneoPilot/releases/download"
        let api = "https://api.github.com/repos/SakuraLoveSmile/KaneoPilot/releases"
        let testPackage = "KaneoPilot-0.2.1-test.70-macos-arm64.dmg"
        for allowed in [SoftwareUpdateSource.releaseListURL,
                        SoftwareUpdateSource.assetURL(tag: "v0.2.1-test.70", name: "manifest.json"),
                        SoftwareUpdateSource.assetURL(tag: "v0.2.1-test.70", name: testPackage),
                        SoftwareUpdateSource.assetURL(tag: "v0.2.0", name: "manifest.json")] {
            check(SoftwareUpdateSource.isTransportURLAllowed(allowed), "allowed test channel transport \(allowed)")
        }
        check(SoftwareUpdateSource.releaseListURL.absoluteString == api + "?per_page=100", "frozen release list URL")
        for forbidden in [api, api + "?per_page=50", api + "?per_page=100&page=2", api + "?page=2&per_page=100",
                          api + "/latest?per_page=100", api + "/123", api + "/tags/v0.2.1-test.70",
                          "https://api.github.com/repos/other/repo/releases?per_page=100",
                          "http://api.github.com/repos/SakuraLoveSmile/KaneoPilot/releases?per_page=100",
                          repository + "/v0.2.1-test.0/manifest.json", repository + "/v0.2.1-test.070/manifest.json",
                          repository + "/v0.2.1-rc.1/manifest.json", repository + "/0.2.1-test.70/manifest.json",
                          repository + "/v0.2.1-test.70/other.json", repository + "/v0.2.1-test.70/manifest.json?x=1",
                          repository + "/v0.2.1-test.70/sub/manifest.json", repository + "/v0.2.1-test.70",
                          repository + "/v0.2.1-test.70/KaneoPilot-0.2.1-test.71-macos-arm64.dmg",
                          repository + "/v0.2.1-test.70/KaneoPilot-0.2.1-test.70-android.apk",
                          repository + "/v0.2.0/KaneoPilot-0.2.1-macos-arm64.dmg",
                          // The Universal package of the retired scheme is no longer a package to fetch.
                          repository + "/v0.2.1-test.70/KaneoPilot-0.2.1-test.70-macos-universal.dmg",
                          repository + "/v0.2.0/KaneoPilot-0.2.0-macos-universal.dmg"] {
            check(!SoftwareUpdateSource.isTransportURLAllowed(URL(string: forbidden)!), "forbidden test channel transport \(forbidden)")
        }
    }

    static func serviceChecks(root: URL) async throws {
        let transport = FixtureTransport()
        let service = GitHubSoftwareUpdateService(transport: transport)
        let selected = try await service.latest(channel: .stable)
        // The downloaded URL remains selected even if another release becomes latest afterwards.
        let cache = root.appendingPathComponent("download")
        let package = try await service.download(selected, cacheDirectory: cache) { _ in }
        check(package.lastPathComponent == selected.name, "installer receives canonical asset filename")
        let downloaded = try Data(contentsOf: package)
        check(downloaded == packageBytes, "verified package saved")
        _ = try await service.download(selected, cacheDirectory: cache) { _ in }
        check(transport.downloads == 1, "verified cache avoids duplicate download")
        check(transport.requested.last == selected.downloadURL, "frozen version download URL")
        for (label, bytes, interrupts) in [("corrupt", Data(repeating: 120, count: packageBytes.count), false),
                                            ("truncated", Data([1]), false),
                                            ("interrupted", packageBytes, true)] {
            let bad = FixtureTransport(bytes: bytes); bad.interrupts = interrupts
            let broken = GitHubSoftwareUpdateService(transport: bad)
            let badCache = root.appendingPathComponent(label)
            do { _ = try await broken.download(selected, cacheDirectory: badCache) { _ in }; check(false, "reject \(label)") }
            catch { assertions += 1 }
            check(!FileManager.default.fileExists(atPath: selected.packageURL(in: badCache).path), "\(label) not installable")
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: badCache.path)) ?? []
            check(!leftovers.contains(where: { $0.hasSuffix(".partial") }), "\(label) partial removed")
        }
    }

    @MainActor static func managerChecks(root: URL) async throws {
        let suite = "local.kaneopilot.update-fixtures.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FixtureService(), installer = FixtureInstaller()
        let clock = TestClock()
        var requestsTermination = 0
        let manager = SoftwareUpdateManager(service: service, installer: installer, defaults: defaults,
            currentVersion: "0.1.0", currentBuild: "2026102101", targetURL: root.appendingPathComponent("KaneoPilot.app"),
            cacheURL: root.appendingPathComponent("manager"), allowsNetwork: true,
            now: { clock.now }, requestTermination: { requestsTermination += 1 })
        check(manager.automaticallyChecks && manager.automaticallyDownloads, "automatic defaults")
        let first = Task { @MainActor in await manager.check() }
        await Task.yield()
        await manager.check()
        await first.value
        check(service.checks == 1 && service.downloads == 1, "repeated check has single request/download")
        check(manager.phase == .ready && manager.canInstall, "automatic flow reaches verified install-ready")
        await manager.checkIfDue()
        check(service.checks == 1, "six hour check spacing")
        await manager.installAndRestart()
        check(requestsTermination == 1 && installer.preparations == 1 && installer.launches == 0,
              "preparation requests normal App termination but never launches helper")
        let cancelledCommit = URL(fileURLWithPath: manager.pendingInstallation!.jobPath)
            .deletingLastPathComponent().appendingPathComponent("commit.json")
        try Data("cancelled fixture commit".utf8).write(to: cancelledCommit)
        manager.cancelInstallation("draft save failed")
        check(manager.pendingInstallation == nil && manager.phase == .ready && installer.launches == 0,
              "failed shutdown retains package without launching installer")
        check(!FileManager.default.fileExists(atPath: cancelledCommit.path), "cancelled exit removes commit gate")
        await manager.installAndRestart()
        let launched = await manager.launchPreparedInstallationAfterShutdown()
        check(launched && installer.launches == 1 && manager.pendingInstallation == nil,
              "successful lifecycle handoff launches installer once")
        await manager.installAndRestart()
        check(manager.phase == .waitingForExit && !manager.canInstall && installer.preparations == 2
              && requestsTermination == 2 && installer.launches == 1,
              "successful handoff cannot prepare another installation while App exit is pending")

        // A successful handoff is terminal for this App lifetime. Establish the failure
        // case independently rather than attempting to reuse that completed lifecycle.
        let failureSuite = "\(suite).helper-launch-failure"
        let failureDefaults = UserDefaults(suiteName: failureSuite)!
        defer { failureDefaults.removePersistentDomain(forName: failureSuite) }
        let failureService = FixtureService(), failureInstaller = FixtureInstaller()
        failureInstaller.failsLaunch = true
        var failureTerminationRequests = 0
        let failureManager = SoftwareUpdateManager(service: failureService, installer: failureInstaller,
            defaults: failureDefaults, currentVersion: "0.1.0", currentBuild: "2026102101",
            targetURL: root.appendingPathComponent("helper-failure/KaneoPilot.app"),
            cacheURL: root.appendingPathComponent("manager-helper-failure"), allowsNetwork: true,
            now: { clock.now }, requestTermination: { failureTerminationRequests += 1 })
        await failureManager.check()
        check(failureService.checks == 1 && failureService.downloads == 1 && failureManager.canInstall,
              "helper failure fixture independently reaches install-ready")
        await failureManager.installAndRestart()
        check(failureInstaller.preparations == 1 && failureTerminationRequests == 1
              && failureManager.phase == .waitingForExit && failureManager.pendingInstallation != nil,
              "helper failure fixture actually prepares and requests termination")
        let failedLaunch = await failureManager.launchPreparedInstallationAfterShutdown()
        check(!failedLaunch && failureInstaller.launches == 1 && failureManager.phase == .ready
              && failureManager.pendingInstallation == nil && failureManager.canInstall
              && failureManager.errorMessage != nil,
              "helper failure cancels termination and permits retry")
        failureInstaller.failsLaunch = false
        await failureManager.installAndRestart()
        check(failureInstaller.preparations == 2 && failureTerminationRequests == 2
              && failureManager.pendingInstallation != nil,
              "failed helper can actually prepare another installation")
        let retryLaunched = await failureManager.launchPreparedInstallationAfterShutdown()
        check(retryLaunched && failureInstaller.launches == 2 && failureManager.pendingInstallation == nil
              && failureManager.phase == .waitingForExit,
              "helper launch retry succeeds and returns to pending App exit")

        manager.automaticallyChecks = false
        manager.automaticallyDownloads = false
        let noNetwork = FixtureService()
        let disabled = SoftwareUpdateManager(service: noNetwork, defaults: defaults,
            currentVersion: "0.1.0", cacheURL: root.appendingPathComponent("disabled"), allowsNetwork: true,
            now: { clock.now })
        await disabled.checkIfDue()
        check(noNetwork.checks == 0, "disabled automatic checking is silent")
        clock.advance(61)
        await disabled.check()
        check(noNetwork.checks == 1 && noNetwork.downloads == 0 && disabled.phase == .available,
              "manual checking works with automatic toggles off")
        noNetwork.failure = true
        clock.advance(61)
        await disabled.check()
        check(disabled.phase == .available && disabled.errorMessage != nil, "network failure retains known release and retry")

        let previewService = FixtureService()
        let preview = SoftwareUpdateManager(service: previewService, defaults: defaults,
            currentVersion: "0.0.0", cacheURL: root.appendingPathComponent("preview"), allowsNetwork: true,
            now: { clock.now })
        preview.automaticallyChecks = true; preview.automaticallyDownloads = true
        await preview.checkIfDue()
        check(previewService.checks == 0, "preview never automatically switches to older stable source")
        clock.advance(61)
        await preview.check()
        check(preview.phase == .available && previewService.downloads == 0 && !preview.canDownload && !preview.canInstall,
              "preview can view official release without automatic package replacement")

        for version in ["0.2.0", "0.3.0"] {
            let upToDateService = FixtureService()
            let upToDate = SoftwareUpdateManager(service: upToDateService, defaults: defaults,
                currentVersion: version, cacheURL: root.appendingPathComponent(version), allowsNetwork: true,
                now: { clock.now })
            clock.advance(61)
            await upToDate.check()
            check(upToDate.phase == .current && upToDateService.downloads == 0, "same/older release never updates \(version)")
        }
        let isolatedService = FixtureService()
        let isolated = SoftwareUpdateManager(service: isolatedService, defaults: defaults,
            currentVersion: "0.1.0", cacheURL: root.appendingPathComponent("isolated"), allowsNetwork: false,
            now: { clock.now })
        isolated.start(); await isolated.check(); await isolated.checkIfDue(); isolated.stop()
        check(isolatedService.checks == 0, "FakeCore/isolated bundle never calls production network")
        manager.stop(); failureManager.stop(); disabled.stop(); preview.stop()
    }

    @MainActor static func cacheAndProgressChecks(root: URL) async throws {
        let suite = "local.kaneopilot.update-retry-fixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = DelayedProgressService(), installer = FixtureInstaller()
        let manager = SoftwareUpdateManager(service: service, installer: installer, defaults: defaults,
            currentVersion: "0.1.0", cacheURL: root.appendingPathComponent("retry"), allowsNetwork: true,
            requestTermination: { })
        await manager.check()
        check(manager.phase == .ready, "first download ready")
        installer.failsPrepare = true
        await manager.installAndRestart()
        check(manager.phase == .ready && manager.canInstall, "valid package remains ready after target/preparation error")
        try FileManager.default.removeItem(at: manager.downloadedPackage!)
        await manager.installAndRestart()
        check(manager.phase == .available && manager.downloadedPackage == nil && manager.canDownload,
              "cache eviction during install restores download action")
        let retry = Task { @MainActor in await manager.download() }
        let deadline = Date().addingTimeInterval(5)
        while await service.downloadCount() < 2, Date() < deadline { await Task.yield() }
        check(manager.phase == .downloading, "retry request in progress")
        await service.emitOldProgress()
        try await Task.sleep(nanoseconds: 20_000_000)
        check(manager.progress == 0, "stale prior request progress cannot change retry")
        await service.emitCurrentProgress()
        try await Task.sleep(nanoseconds: 20_000_000)
        check(manager.progress == 0.25, "current request progress still updates")
        await service.finishRetry(); await retry.value
        check(manager.phase == .ready && manager.progress == 1, "retry reaches verified ready")
        manager.stop()
    }

    static func rejectsAsync(_ message: String, _ action: () async throws -> Void) async {
        do { try await action(); check(false, message) } catch { assertions += 1 }
    }

    /// The same vectors drive the Python release tools and the Android client.
    static func versionVectorChecks(_ vectors: [String: Any]) throws {
        let versions = vectors["versions"] as! [String: Any]
        let valid = versions["valid"] as! [String], invalid = versions["invalid"] as! [String]
        check(!valid.isEmpty && !invalid.isEmpty, "version vectors are not empty")
        for text in valid {
            let parsed = try SoftwareVersion(text)
            _ = try SoftwareVersion(tag: "v" + text)
            check(parsed.isTest == text.contains("-test.") && parsed.isDev == text.contains("-dev."),
                  "prerelease grammar matches the marker: \(text)")
        }
        for text in invalid {
            rejects("reject invalid version \(text.debugDescription)") { _ = try SoftwareVersion(text) }
            rejects("reject invalid tag v\(text.debugDescription)") { _ = try SoftwareVersion(tag: "v" + text) }
        }
        for tag in (vectors["tags"] as! [String: Any])["invalid"] as! [String] {
            rejects("reject invalid tag \(tag.debugDescription)") { _ = try SoftwareVersion(tag: tag) }
        }
        let ordering = vectors["ordering"] as! [String: Any]
        for list in ordering["ascending"] as! [[String]] {
            let parsed = try list.map { try SoftwareVersion($0) }
            for low in parsed.indices {
                for high in parsed.indices where low < high {
                    check(parsed[low] < parsed[high] && !(parsed[high] < parsed[low]) && parsed[low] != parsed[high],
                          "\(list[low]) sorts below \(list[high])")
                }
            }
        }
        let offers = (vectors["offers"] as! [String: Any])["cases"] as! [[String: Any]]
        for item in offers {
            if let platforms = item["platforms"] as? [String], !platforms.contains("macos") { continue }
            let name = item["name"] as! String
            let installed = try SoftwareVersion(item["installed"] as! String)
            let candidate = try SoftwareVersion(item["candidate"] as! String)
            let offered = SoftwareVersion.isUpdate(installed: installed, installedBuild: item["installed_build"] as! String,
                candidate: candidate, candidateBuild: item["candidate_build"] as! Int)
            check(offered == (item["offered"] as! Bool), "offer rule: \(name)")
        }
        check(SoftwareVersion.buildNumber("12") == 12 && SoftwareVersion.buildNumber("007") == 7
              && SoftwareVersion.buildNumber("") == nil && SoftwareVersion.buildNumber("1 ") == nil
              && SoftwareVersion.buildNumber("未知") == nil && SoftwareVersion.buildNumber("1234567890123456789") == nil,
              "build numbers are 1–18 ASCII digits")
    }

    static func testReleaseParserChecks() throws {
        let expected = fixtureRelease(version: "0.2.1-dev.70", build: 70, branch: "feat/update-channel")
        check(expected.isDev && expected.channel == "dev" && expected.branch == "feat/update-channel", "dev fixture shape")
        try expected.validate()
        let (release, manifest) = fixtureObjects(expected)
        check(release["prerelease"] as? Bool == true && manifest["channel"] as? String == "dev"
              && manifest["base_version"] as? String == "0.2.1", "test fixture objects")
        rejects("the stable-only rule refuses a test pre-release") { _ = try SoftwareReleaseParser.manifestURL(releaseData: json(release)) }
        rejects("the stable-only parse refuses a test pre-release") {
            _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(manifest))
        }
        let manifestURL = try SoftwareReleaseParser.manifestURL(releaseData: json(release), channel: .dev)
        check(manifestURL == SoftwareUpdateSource.assetURL(tag: expected.tag, name: "manifest.json"), "test manifest URL")
        let decoded = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(manifest), channel: .dev)
        check(decoded == expected && decoded.channel == "dev" && decoded.branch == "feat/update-channel"
              && decoded.buildNumber == 70, "test manifest keeps channel, branch and the build number")

        // Release-level identity: tag form, draft flag, pre-release flag and release page must agree.
        var releaseChanges: [(String, [String: Any])] = []
        var notPrerelease = release; notPrerelease["prerelease"] = false
        releaseChanges.append(("test tag without the pre-release flag", notPrerelease))
        var draft = release; draft["draft"] = true
        releaseChanges.append(("draft", draft))
        var foreignPage = release; foreignPage["html_url"] = "https://github.com/other/repo/releases/tag/v0.2.1-test.70"
        releaseChanges.append(("foreign release page", foreignPage))
        for tag in ["v0.2.1-test.0", "v0.2.1-test.01", "v0.2.1-rc.1", "v0.2.1-TEST.70", "0.2.1-test.70"] {
            var changed = release; changed["tag_name"] = tag
            releaseChanges.append(("tag \(tag)", changed))
        }
        for (label, changed) in releaseChanges {
            rejects("reject release: \(label)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(changed), manifestData: json(manifest), channel: .dev)
            }
        }
        var stableWithPrerelease = fixtureObjects(fixtureRelease()).0; stableWithPrerelease["prerelease"] = true
        rejects("a stable tag marked as pre-release") {
            _ = try SoftwareReleaseParser.manifestURL(releaseData: json(stableWithPrerelease), channel: .dev)
        }

        // Manifest-level identity of a test build.
        let longBranch = String(repeating: "b", count: 101)
        var manifestChanges: [(String, [String: Any])] = []
        func variant(_ label: String, _ change: (inout [String: Any]) -> Void) {
            var changed = manifest; change(&changed)
            manifestChanges.append((label, changed))
        }
        variant("channel stable") { $0["channel"] = "stable" }
        variant("channel beta") { $0["channel"] = "beta" }
        variant("channel missing") { $0["channel"] = nil }
        variant("base version differs") { $0["base_version"] = "0.2.2" }
        variant("base version missing") { $0["base_version"] = nil }
        variant("branch missing") { $0["branch"] = nil }
        variant("branch empty") { $0["branch"] = "" }
        variant("branch too long") { $0["branch"] = longBranch }
        variant("branch not ASCII") { $0["branch"] = "分支" }
        variant("branch control character") { $0["branch"] = "feat\nupdate" }
        variant("version differs") { $0["version"] = "0.2.1-test.71" }
        variant("tag differs") { $0["tag"] = "v0.2.1-test.71" }
        variant("build number is not the test serial") {
            $0["build_number"] = 71
            var artifacts = $0["artifacts"] as! [[String: Any]]
            artifacts[0]["build_number"] = 71
            $0["artifacts"] = artifacts
        }
        for (label, changed) in manifestChanges {
            rejects("reject manifest: \(label)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(changed), channel: .dev)
            }
        }
        var displayBranch = manifest; displayBranch["branch"] = String(repeating: "a", count: 100)
        _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(displayBranch), channel: .dev)
        var spacedBranch = manifest; spacedBranch["branch"] = "feat/a b~"
        _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(spacedBranch), channel: .dev)

        // A stable manifest must not claim to be a test build, and a stable record carries no test fields.
        let (stableRelease, stableManifest) = fixtureObjects(fixtureRelease())
        for channel in ["test", "beta"] {
            var changed = stableManifest; changed["channel"] = channel
            rejects("stable release with channel \(channel)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(stableRelease), manifestData: json(changed))
            }
        }

        // Records saved by the updater must be internally consistent, and older records stay readable.
        rejects("test record without channel") { try rebuilt(expected, channel: nil, branch: expected.branch).validate() }
        rejects("test record without branch") { try rebuilt(expected, channel: "test", branch: nil).validate() }
        rejects("test record with an empty branch") { try rebuilt(expected, channel: "test", branch: "").validate() }
        rejects("test record whose build is not its serial") {
            try rebuilt(expected, buildNumber: 71, channel: "test", branch: expected.branch).validate()
        }
        rejects("stable record marked as test") { try rebuilt(fixtureRelease(), channel: "test", branch: "x").validate() }
        rejects("stable record with a branch") { try rebuilt(fixtureRelease(), channel: nil, branch: "x").validate() }
        let encoded = try JSONEncoder().encode(expected)
        let roundtrip = try JSONDecoder().decode(SoftwareRelease.self, from: encoded)
        check(roundtrip == expected, "test record JSON roundtrip")
        var oldRecord = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixtureRelease())) as! [String: Any]
        oldRecord["channel"] = nil; oldRecord["branch"] = nil
        let restored = try JSONDecoder().decode(SoftwareRelease.self, from: JSONSerialization.data(withJSONObject: oldRecord))
        check(restored == fixtureRelease() && restored.channel == nil && restored.branch == nil, "records without channel fields still decode")
        try restored.validate()
    }

    static func channelServiceChecks() async throws {
        let stable = fixtureRelease(version: "0.2.0", build: 10)
        let older = fixtureRelease(version: "0.2.1-dev.9", build: 9, branch: "feat/older")
        let newest = fixtureRelease(version: "0.2.1-dev.70", build: 70, branch: "feat/newest")
        let newerBase = fixtureRelease(version: "0.3.0-dev.5", build: 5, branch: "feat/base")
        let released = fixtureRelease(version: "0.2.1", build: 75)
        let latestURL = SoftwareUpdateSource.latestURL, listURL = SoftwareUpdateSource.releaseListURL
        func manifestURL(_ release: SoftwareRelease) -> URL {
            SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json")
        }

        // The newest test pre-release beats an older stable release; builds sort numerically (70 above 9).
        let transport = try ChannelTransport(stable: stable, listed: [stable, older, newest])
        let selected = try await GitHubSoftwareUpdateService(transport: transport).latest(channel: .dev)
        check(selected == newest, "channel on: the newest test pre-release wins")
        check(transport.requested == [latestURL, listURL, manifestURL(newest)],
              "channel on: stable answer, release list, then only the winner's manifest")
        check(transport.apiRequests == 2, "channel on: two API requests")
        check(transport.requested.allSatisfy { SoftwareUpdateSource.isTransportURLAllowed($0) }, "every request is on the transport whitelist")
        let reversed = try ChannelTransport(stable: stable, listed: [newest, older, stable])
        let sameWinner = try await GitHubSoftwareUpdateService(transport: reversed).latest(channel: .dev)
        check(sameWinner == newest, "the list order does not matter")

        // A higher base wins whatever its build number; the build rule belongs to the update decision.
        let baseTransport = try ChannelTransport(stable: stable, listed: [newest, newerBase])
        let baseWinner = try await GitHubSoftwareUpdateService(transport: baseTransport).latest(channel: .dev)
        check(baseWinner == newerBase, "a higher base version wins")

        // A stable release above every test build wins, and it equals the channel-off answer.
        let stableTransport = try ChannelTransport(stable: released, listed: [older, newest, released])
        let stableWinner = try await GitHubSoftwareUpdateService(transport: stableTransport).latest(channel: .dev)
        check(stableWinner == released && stableWinner.channel == nil, "channel on: the stable release can win")
        check(stableTransport.requested == [latestURL, listURL, manifestURL(released)], "the losing test manifest is never read")
        let offTransport = try ChannelTransport(stable: released, listed: [older, newest, released])
        let offWinner = try await GitHubSoftwareUpdateService(transport: offTransport).latest(channel: .stable)
        check(offWinner == stableWinner, "the stable candidate is the same with the channel on and off")
        check(offTransport.requested == [latestURL, manifestURL(released)] && offTransport.apiRequests == 1,
              "channel off: one API request and the stable manifest")

        // No test pre-release at all.
        let plainTransport = try ChannelTransport(stable: stable, listed: [stable])
        let plain = try await GitHubSoftwareUpdateService(transport: plainTransport).latest(channel: .dev)
        check(plain == stable && plainTransport.requested == [latestURL, listURL, manifestURL(stable)], "no test pre-release: stable")

        // Entries that are not published test pre-releases are ignored, whatever their version.
        func entry(_ version: String, build: Int, tag: String? = nil, _ change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
            var object = fixtureObjects(fixtureRelease(version: version, build: build)).0
            if let tag {
                object["tag_name"] = tag
                object["html_url"] = SoftwareUpdateSource.pageURL(tag: tag).absoluteString
            }
            change(&object)
            return object
        }
        let ignored = try ChannelTransport(stable: stable, listed: [older])
        let unusable: [Any] = [
            entry("0.9.0-dev.999", build: 999) { $0["draft"] = true },
            entry("0.8.0-dev.998", build: 998) { $0["prerelease"] = false },
            entry("0.7.0", build: 997) { $0["prerelease"] = true },
            entry("0.6.0-dev.996", build: 996, tag: "v0.6.0-rc.1"),
            entry("0.5.0-dev.995", build: 995, tag: "v0.5.0-dev.0"),
            entry("0.5.1-dev.995", build: 995, tag: "nightly"),
            entry("0.4.0-dev.994", build: 994) { $0["html_url"] = "https://github.com/other/repo/releases/tag/v0.4.0-dev.994" },
            ["unexpected": 1] as [String: Any],
            "not a release" as Any]
        ignored.listEntries = unusable + [fixtureObjects(older).0 as Any]
        let usable = try await GitHubSoftwareUpdateService(transport: ignored).latest(channel: .dev)
        check(usable == older, "drafts, mismatched flags, unknown tags and malformed entries are ignored")
        let listBytes = try JSONSerialization.data(withJSONObject: ignored.listEntries)
        let newestTag = try SoftwareReleaseParser.newestPrereleaseTag(listData: listBytes, channel: .dev)
        check(newestTag == "v0.2.1-dev.9", "newest valid test tag in the list")
        let unusableTag = try SoftwareReleaseParser.newestPrereleaseTag(listData: JSONSerialization.data(withJSONObject: unusable), channel: .dev)
        check(unusableTag == nil, "no valid test pre-release in a list of unusable entries")
        rejects("a list that is not an array") { _ = try SoftwareReleaseParser.newestPrereleaseTag(listData: Data("{}".utf8), channel: .dev) }
        rejects("an oversize release list") {
            _ = try SoftwareReleaseParser.newestPrereleaseTag(listData: Data(repeating: 32, count: SoftwareUpdateSource.releaseListLimit + 1), channel: .dev)
        }

        // A broken winner is an error, never a silent fall back to another candidate.
        typealias ManifestChange = (inout [String: Any]) -> Void
        let breaks: [(String, ManifestChange)] = [
            ("channel stable", { $0["channel"] = "stable" }),
            ("channel missing", { $0["channel"] = nil }),
            ("base version", { $0["base_version"] = "0.2.2" }),
            ("branch missing", { $0["branch"] = nil }),
            ("tag", { $0["tag"] = "v0.2.1-dev.71" })]
        for (label, change) in breaks {
            let broken = try ChannelTransport(stable: stable, listed: [older, newest])
            var manifest = fixtureObjects(newest).1; change(&manifest)
            broken.manifests[manifestURL(newest)] = try json(manifest)
            let service = GitHubSoftwareUpdateService(transport: broken)
            await rejectsAsync("winner manifest: \(label)") { _ = try await service.latest(channel: .dev) }
            check(!broken.requested.contains(manifestURL(stable)) && !broken.requested.contains(manifestURL(older)),
                  "no fallback after a bad winner manifest: \(label)")
        }
        let missing = try ChannelTransport(stable: stable, listed: [older, newest])
        missing.manifests[manifestURL(newest)] = nil
        let missingService = GitHubSoftwareUpdateService(transport: missing)
        await rejectsAsync("winner manifest cannot be read") { _ = try await missingService.latest(channel: .dev) }
        check(!missing.requested.contains(manifestURL(stable)), "no fallback when the winner's manifest is unreadable")

        // Any failing request fails the whole check: no partial result.
        let noLatest = try ChannelTransport(stable: stable, listed: [newest])
        noLatest.failing = [latestURL]
        let noLatestService = GitHubSoftwareUpdateService(transport: noLatest)
        await rejectsAsync("stable answer fails") { _ = try await noLatestService.latest(channel: .dev) }
        check(noLatest.requested == [latestURL], "a failing stable answer ends the check at once")
        let noList = try ChannelTransport(stable: stable, listed: [newest])
        noList.failing = [listURL]
        let noListService = GitHubSoftwareUpdateService(transport: noList)
        await rejectsAsync("release list fails") { _ = try await noListService.latest(channel: .dev) }
        check(noList.requested == [latestURL, listURL], "a failing release list ends the check before any manifest")
        let noLatestOff = try ChannelTransport(stable: stable, listed: [])
        noLatestOff.failing = [latestURL]
        let noLatestOffService = GitHubSoftwareUpdateService(transport: noLatestOff)
        await rejectsAsync("stable answer fails with the channel off") { _ = try await noLatestOffService.latest(channel: .stable) }

        // /releases/latest never answers with a pre-release.
        let wrongLatest = try ChannelTransport(stable: stable, listed: [newest])
        wrongLatest.latestObject = fixtureObjects(newest).0
        let wrongLatestService = GitHubSoftwareUpdateService(transport: wrongLatest)
        await rejectsAsync("a test build as the latest stable release") { _ = try await wrongLatestService.latest(channel: .dev) }
        await rejectsAsync("a test build as the latest stable release, channel off") { _ = try await wrongLatestService.latest(channel: .stable) }
    }

    /// KP-B01: the Mac package is Apple Silicon only. The Universal package of the retired scheme is no package
    /// for this App, whether a release page, a manifest, a saved record or the architecture list names it.
    static func armPackageChecks() throws {
        check(SoftwareUpdateSource.macArchitectures == ["arm64"], "the Mac architecture set is arm64 only")
        check(SoftwareUpdateSource.macPackageName(version: "0.3.0") == "KaneoPilot-0.3.0-macos-arm64.dmg"
              && SoftwareUpdateSource.macPackageName(version: "0.3.0-dev.80") == "KaneoPilot-0.3.0-dev.80-macos-arm64.dmg",
              "the Mac package carries the arm64 suffix")
        for version in ["0.2.0", "0.3.0-dev.80"] {
            let isPrerelease = version.contains("-dev.")
            let expected = fixtureRelease(version: version, build: isPrerelease ? 80 : 10)
            check(expected.name == "KaneoPilot-\(version)-macos-arm64.dmg", "the fixture names the arm64 package: \(version)")
            try expected.validate()
            let (release, manifest) = fixtureObjects(expected)
            let parsed = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(manifest), channel: isPrerelease ? .dev : .stable)
            check(parsed == expected, "an arm64 release parses: \(version)")

            rejects("a Universal record: \(version)") { try retiredUniversalRecord(expected).validate() }
            let (universalRelease, universalManifest) = retiredUniversalObjects(expected)
            rejects("a Universal release: \(version)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(universalRelease), manifestData: json(universalManifest), channel: isPrerelease ? .dev : .stable)
            }
            var onlyUniversalAsset = release
            onlyUniversalAsset["assets"] = universalRelease["assets"]
            rejects("only the Universal package on the release page: \(version)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(onlyUniversalAsset), manifestData: json(manifest), channel: isPrerelease ? .dev : .stable)
            }
            var universalNamed = manifest
            universalNamed["artifacts"] = universalManifest["artifacts"]
            rejects("a Universal package named in the manifest: \(version)") {
                _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(universalNamed), channel: isPrerelease ? .dev : .stable)
            }
            for architectures in [["arm64", "x86_64"], ["x86_64", "arm64"], ["x86_64"], ["arm64", "arm64"], ["ARM64"], [String]()] {
                var changed = manifest
                var artifacts = changed["artifacts"] as! [[String: Any]]
                artifacts[0]["architectures"] = architectures; changed["artifacts"] = artifacts
                rejects("architectures \(architectures): \(version)") {
                    _ = try SoftwareReleaseParser.parse(releaseData: json(release), manifestData: json(changed), channel: isPrerelease ? .dev : .stable)
                }
            }
        }
    }

    /// KP-B01: a release that is not newer than the installed build is no update, whatever its package looks
    /// like, so the retired Universal releases never turn a check into an error and are never read.
    static func versionFirstServiceChecks() async throws {
        let retired = fixtureRelease(version: "0.2.0", build: 10)
        let retiredTest = fixtureRelease(version: "0.3.0-dev.75", build: 75, branch: "feat/update-channel")
        let test80 = fixtureRelease(version: "0.3.0-dev.80", build: 80, branch: "feat/update-channel")
        let release030 = fixtureRelease(version: "0.3.0", build: 90)
        let latestURL = SoftwareUpdateSource.latestURL, listURL = SoftwareUpdateSource.releaseListURL
        func manifestURL(_ release: SoftwareRelease) -> URL {
            SoftwareUpdateSource.assetURL(tag: release.tag, name: "manifest.json")
        }
        let installed = try SoftwareVersion("0.3.0-dev.76")

        // The latest stable release is the Universal v0.2.0, older than the installed build: no update, manifest unread.
        let stableOnly = try ChannelTransport(stable: retired, listed: [])
        try serveRetired(retired, in: stableOnly)
        let stableService = GitHubSoftwareUpdateService(transport: stableOnly)
        let olderStable = try await stableService.latestUpdate(channel: .stable, newerThan: installed)
        check(olderStable == nil && stableOnly.requested == [latestURL],
              "an older Universal stable release is no update and its manifest is not read")
        await rejectsAsync("a Universal release read as the candidate itself") { _ = try await stableService.latest(channel: .stable) }

        // With the test channel on, the newest test build is a Universal one that is not newer either.
        let channelOn = try ChannelTransport(stable: retired, listed: [retiredTest])
        try serveRetired(retired, in: channelOn)
        try serveRetired(retiredTest, in: channelOn, listIndex: 0)
        let olderBuilds = try await GitHubSoftwareUpdateService(transport: channelOn)
            .latestUpdate(channel: .dev, newerThan: installed)
        check(olderBuilds == nil && channelOn.requested == [latestURL, listURL],
              "channel on: older Universal builds are no update and no manifest is read")

        // A newer arm64 test build is offered; only the winner's manifest is read.
        let newer = try ChannelTransport(stable: retired, listed: [retiredTest, test80])
        try serveRetired(retired, in: newer)
        try serveRetired(retiredTest, in: newer, listIndex: 0)
        let offered = try await GitHubSoftwareUpdateService(transport: newer)
            .latestUpdate(channel: .dev, newerThan: installed)
        check(offered == test80 && newer.requested == [latestURL, listURL, manifestURL(test80)],
              "channel on: a newer arm64 test build is offered and the Universal manifests stay unread")
        check(newer.requested.allSatisfy { SoftwareUpdateSource.isTransportURLAllowed($0) }, "every request is on the transport whitelist")

        // The stable release of the same base sits above the installed test build.
        let stableUp = try ChannelTransport(stable: release030, listed: [])
        let stableUpAnswer = try await GitHubSoftwareUpdateService(transport: stableUp)
            .latestUpdate(channel: .stable, newerThan: installed)
        check(stableUpAnswer == release030 && stableUp.requested == [latestURL, manifestURL(release030)],
              "the stable release of the same base is above the installed test build")

        // Equal is no update; a Universal release that is newer than the installed build is an error, never an offer.
        let same = try ChannelTransport(stable: retired, listed: [])
        let sameService = GitHubSoftwareUpdateService(transport: same)
        let sameVersion = try SoftwareVersion("0.2.0"), belowVersion = try SoftwareVersion("0.1.9")
        let sameAnswer = try await sameService.latestUpdate(channel: .stable, newerThan: sameVersion)
        check(sameAnswer == nil && same.requested == [latestURL], "the installed version itself is no update")
        let belowAnswer = try await sameService.latestUpdate(channel: .stable, newerThan: belowVersion)
        check(belowAnswer == retired && same.requested == [latestURL, latestURL, manifestURL(retired)],
              "an arm64 release above the installed version is read and returned")
        let newerUniversal = try ChannelTransport(stable: retired, listed: [])
        try serveRetired(retired, in: newerUniversal)
        let newerUniversalService = GitHubSoftwareUpdateService(transport: newerUniversal)
        await rejectsAsync("a newer Universal release is never offered") {
            _ = try await newerUniversalService.latestUpdate(channel: .stable, newerThan: belowVersion)
        }
        check(newerUniversal.requested == [latestURL, manifestURL(retired)], "a newer release is judged by its manifest")
    }

    /// KP-B01: an installed arm64 build stays current next to the retired Universal releases, and the saved
    /// candidate of the old line is dropped quietly instead of being offered or reported.
    @MainActor static func versionFirstManagerChecks(root: URL) async throws {
        let releaseKey = "softwareUpdate.release", channelKey = "softwareUpdate.channel"
        let retired = fixtureRelease(version: "0.2.0", build: 10)
        let retiredTest = fixtureRelease(version: "0.3.0-dev.75", build: 75, branch: "feat/update-channel")
        let test80 = fixtureRelease(version: "0.3.0-dev.80", build: 80, branch: "feat/update-channel")
        let latestURL = SoftwareUpdateSource.latestURL, listURL = SoftwareUpdateSource.releaseListURL
        let fm = FileManager.default

        var suites: [String] = []
        defer { for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) } }
        func freshDefaults(channel: SoftwareUpdateChannel) -> UserDefaults {
            let suite = "local.kaneopilot.update-arm-fixtures.\(UUID().uuidString)"
            suites.append(suite)
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(channel.rawValue, forKey: channelKey)
            return defaults
        }
        /// The installed build is the first arm64 test build, `0.3.0-test.76`, unless said otherwise.
        @MainActor func makeManager(_ name: String, _ service: any SoftwareUpdateServing,
                                    defaults: UserDefaults) -> SoftwareUpdateManager {
            SoftwareUpdateManager(service: service, installer: FixtureInstaller(), defaults: defaults,
                currentVersion: "0.3.0-dev.76", currentBuild: "76",
                targetURL: root.appendingPathComponent("arm-target-\(name)/KaneoPilot.app"),
                cacheURL: root.appendingPathComponent("arm-\(name)", isDirectory: true),
                allowsNetwork: true, requestTermination: { })
        }
        func save(_ record: SoftwareRelease, in defaults: UserDefaults, cache: URL) throws -> URL {
            try defaults.set(JSONEncoder().encode(record), forKey: releaseKey)
            let package = record.packageURL(in: cache)
            try fm.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
            try packageBytes.write(to: package)
            return package.deletingLastPathComponent()
        }

        // The latest stable release is the Universal v0.2.0: current, no error, nothing read.
        let stableTransport = try ChannelTransport(stable: retired, listed: [])
        try serveRetired(retired, in: stableTransport)
        let off = makeManager("stable", GitHubSoftwareUpdateService(transport: stableTransport), defaults: freshDefaults(channel: .stable))
        await off.check()
        check(off.phase == .current && off.release == nil && off.errorMessage == nil && off.lastCheckedAt != nil,
              "an installed arm64 build is current next to the retired Universal stable release")
        check(stableTransport.requested == [latestURL], "the retired stable release's manifest is not read")
        check(off.statusText == "当前已是最新正式版，或当前版本高于已发布版本", "the current status is shown, not an error")

        // The same for a test channel whose newest test build is Universal: the first check after the hand-made
        // install finds the saved candidate of the old line, drops it with its package, and is current.
        let oldLine = try ChannelTransport(stable: retired, listed: [retiredTest])
        try serveRetired(retired, in: oldLine)
        try serveRetired(retiredTest, in: oldLine, listIndex: 0)
        let oldDefaults = freshDefaults(channel: .dev)
        let old = makeManager("old-line", GitHubSoftwareUpdateService(transport: oldLine), defaults: oldDefaults)
        let universalFolder = try save(retiredUniversalRecord(retiredTest), in: oldDefaults, cache: old.cacheURL)
        await old.restoreCachedRelease()
        check(old.release == nil && old.phase == .idle && old.errorMessage == nil && old.downloadedPackage == nil
              && oldDefaults.data(forKey: releaseKey) == nil && !fm.fileExists(atPath: universalFolder.path),
              "a saved Universal candidate is dropped quietly with its package")
        await old.check()
        check(old.phase == .current && old.release == nil && old.errorMessage == nil && oldLine.requested == [latestURL, listURL],
              "channel on: the retired Universal builds leave the installed arm64 build current")

        // A saved arm64 candidate that the installed build has caught up with is dropped the same way.
        let caughtDefaults = freshDefaults(channel: .dev)
        let caught = makeManager("caught-up", ChannelService(stable: retired), defaults: caughtDefaults)
        let caughtFolder = try save(fixtureRelease(version: "0.3.0-dev.75", build: 75, branch: "feat/update-channel"),
                                    in: caughtDefaults, cache: caught.cacheURL)
        await caught.restoreCachedRelease()
        check(caught.release == nil && caught.phase == .idle && caught.errorMessage == nil
              && caughtDefaults.data(forKey: releaseKey) == nil && !fm.fileExists(atPath: caughtFolder.path),
              "a saved candidate that is not newer than the installed build is dropped with its package")

        // A saved arm64 candidate above the installed build still comes back verified.
        let keptDefaults = freshDefaults(channel: .dev)
        let kept = makeManager("kept", ChannelService(stable: retired), defaults: keptDefaults)
        let keptFolder = try save(test80, in: keptDefaults, cache: kept.cacheURL)
        await kept.restoreCachedRelease()
        check(kept.release == test80 && kept.phase == .ready && kept.downloadedPackage == test80.packageURL(in: kept.cacheURL)
              && fm.fileExists(atPath: keptFolder.path) && keptDefaults.data(forKey: releaseKey) != nil,
              "a saved arm64 candidate above the installed build is restored and verified")

        // A newer arm64 test build is offered next to the Universal ones.
        let offer = try ChannelTransport(stable: retired, listed: [retiredTest, test80])
        try serveRetired(retired, in: offer)
        try serveRetired(retiredTest, in: offer, listIndex: 0)
        let offering = makeManager("offer", GitHubSoftwareUpdateService(transport: offer), defaults: freshDefaults(channel: .dev))
        offering.automaticallyDownloads = false
        await offering.check()
        check(offering.phase == .available && offering.release == test80 && offering.errorMessage == nil
              && offer.requested == [latestURL, listURL, SoftwareUpdateSource.assetURL(tag: test80.tag, name: "manifest.json")],
              "a newer arm64 test build is offered next to the retired Universal builds")
        offering.stop(); off.stop(); old.stop(); caught.stop(); kept.stop()
    }

    /// KP-U02: the opt-in switch, its effect on checking, downloading and installing, and the races around it.
    @MainActor static func channelManagerChecks(root: URL) async throws {
        let releaseKey = "softwareUpdate.release", channelKey = "softwareUpdate.channel"
        let closeNotice = "更新通道已收窄，已移除待安装的开发版。"
        let stable = fixtureRelease(version: "0.2.0", build: 10)
        let released = fixtureRelease(version: "0.2.1", build: 75)
        let test70 = fixtureRelease(version: "0.2.1-dev.70", build: 70, branch: "feat/update-channel")
        let test71 = fixtureRelease(version: "0.2.1-dev.71", build: 71, branch: "feat/update-channel")
        let fm = FileManager.default
        let clock = TestClock()

        var suites: [String] = []
        defer { for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) } }
        func freshDefaults(channel: SoftwareUpdateChannel? = nil) -> UserDefaults {
            let suite = "local.kaneopilot.update-channel-fixtures.\(UUID().uuidString)"
            suites.append(suite)
            let defaults = UserDefaults(suiteName: suite)!
            if let channel { defaults.set(channel.rawValue, forKey: channelKey) }
            return defaults
        }
        /// Every manager gets its own cache directory `channel-<name>`; two managers with one name share it.
        @MainActor func makeManager(_ name: String, _ service: any SoftwareUpdateServing,
                         installer: any SoftwareUpdateInstalling = FixtureInstaller(),
                         defaults: UserDefaults? = nil, channel: SoftwareUpdateChannel? = nil,
                         version: String = "0.1.0", build: String = "5",
                         requestTermination: @escaping @MainActor () -> Void = { }) -> SoftwareUpdateManager {
            SoftwareUpdateManager(service: service, installer: installer,
                defaults: defaults ?? freshDefaults(channel: channel),
                currentVersion: version, currentBuild: build,
                targetURL: root.appendingPathComponent("channel-target-\(name)/KaneoPilot.app"),
                cacheURL: root.appendingPathComponent("channel-\(name)", isDirectory: true),
                allowsNetwork: true, now: { clock.now }, requestTermination: requestTermination)
        }
        func eventually(_ condition: () async -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if await condition() { return true }
                _ = try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return await condition()
        }

        // Preferences: the test channel is the default, persisted, and never active in a development preview.
        let plain = makeManager("defaults", ChannelService(stable: stable, test: test70))
        check(plain.channel == .dev && plain.prereleaseChannelActive && plain.canChangeChannel,
              "the test channel is the default")
        let previewService = ChannelService(stable: stable, test: test70)
        let preview = makeManager("preview", previewService, channel: .dev, version: "0.0.0", build: "1")
        check(preview.channel == .dev && !preview.prereleaseChannelActive && !preview.canChangeChannel,
              "a development preview keeps the stored value but never takes part")
        await preview.check()
        check(previewService.flags == [.stable] && preview.release == stable && preview.phase == .available
              && !preview.canDownload && !preview.canInstall, "a development preview checks stable releases only")
        let isolated = SoftwareUpdateManager(service: ChannelService(stable: stable), defaults: freshDefaults(),
            currentVersion: "0.1.0", cacheURL: root.appendingPathComponent("channel-isolated"), allowsNetwork: false)
        check(!isolated.canChangeChannel, "the isolated preview cannot switch the channel")
        let persistDefaults = freshDefaults(channel: .stable)
        let writer = makeManager("persist-a", ChannelService(stable: stable), defaults: persistDefaults)
        writer.automaticallyChecks = false
        writer.channel = .dev
        check(persistDefaults.string(forKey: channelKey) == "dev", "turning the channel on is saved")
        let reader = makeManager("persist-b", ChannelService(stable: stable), defaults: persistDefaults)
        check(reader.channel != .stable && reader.prereleaseChannelActive, "a new App start reads the choice back")
        writer.channel = .stable
        check(persistDefaults.string(forKey: channelKey) == "stable", "turning the channel off is saved")

        // Channel off is the stable-only behaviour; channel on offers a newer test build.
        let offService = ChannelService(stable: stable, test: test70)
        let off = makeManager("off", offService, channel: .stable)
        await off.check()
        check(offService.flags == [.stable] && off.release == stable && off.phase == .ready && offService.downloads == 1,
              "channel off: the stable release is checked and downloaded")
        check(off.statusText == "更新已下载并校验，等待安装", "channel off: stable ready text")
        let onService = ChannelService(stable: stable, test: test70)
        let on = makeManager("on", onService, channel: .dev)
        on.automaticallyDownloads = false
        await on.check()
        check(onService.flags == [.dev] && on.release == test70 && on.phase == .available
              && on.canDownload && !on.canInstall, "channel on: the newer test build is offered")
        check(on.statusText == "发现开发版 0.2.1-dev.70", "available test build text")
        await on.download()
        check(on.phase == .ready && on.canInstall && on.downloadedPackage == test70.packageURL(in: on.cacheURL),
              "the test build downloads into its own package folder")
        check(on.statusText == "0.2.1-dev.70（开发版）已下载并校验", "ready test build text")

        // The update decision at the manager follows the shared rule, including build numbers.
        typealias Rule = (name: String, installed: String, build: String, channelOn: Bool,
                          stable: SoftwareRelease, test: SoftwareRelease?, offered: SoftwareRelease?)
        let rules: [Rule] = [
            ("installed test, next test", "0.2.1-dev.70", "70", true, stable, test71, test71),
            ("installed test, same test", "0.2.1-dev.71", "71", true, stable, test71, nil),
            ("installed test with a non-integer build", "0.2.1-dev.70", "abc", true, stable, test71, nil),
            ("installed stable, test of the same base", "0.2.1", "75", true, stable, test70, nil),
            ("installed test, stable of the same base", "0.2.1-dev.70", "70", true, released, test71, released),
            ("installed test, stable built earlier", "0.2.1-dev.70", "70", true,
             fixtureRelease(version: "0.2.1", build: 60), nil, nil),
            ("channel off, installed test, newer stable", "0.2.1-dev.70", "70", false, released, test71, released),
            ("channel off, installed test, lower stable", "0.2.1-dev.70", "70", false, stable, test71, nil),
            ("installed stable, test with a newer build", "0.2.0", "10", true, stable, test70, test70),
            ("installed stable, test with an older build", "0.2.0", "80", true, stable, test70, nil)]
        for (index, rule) in rules.enumerated() {
            let ruled = makeManager("rule-\(index)", ChannelService(stable: rule.stable, test: rule.test),
                                    channel: rule.channelOn ? .dev : .stable,
                                    version: rule.installed, build: rule.build)
            ruled.automaticallyDownloads = false
            await ruled.check()
            if let offered = rule.offered {
                check(ruled.phase == .available && ruled.release == offered, "offered: \(rule.name)")
            } else {
                check(ruled.phase == .current && ruled.release == nil && ruled.errorMessage == nil, "not offered: \(rule.name)")
            }
        }
        let installedTest = makeManager("installed-test", ChannelService(stable: stable), channel: .stable,
                                        version: "0.2.1-dev.70", build: "70")
        check(installedTest.installedIsPrerelease && !installedTest.prereleaseChannelActive && !on.installedIsPrerelease,
              "an installed test build is recognised, whatever the switch says")
        let rogue = makeManager("rogue", HeldDownloadService(release: test70), channel: .stable)
        await rogue.check()
        check(rogue.release == nil && rogue.phase == .idle && rogue.errorMessage?.contains("通道") == true,
              "a test build is never accepted while the channel is off")

        // Closing the channel withdraws a pending test build: candidate, package and saved record.
        let closeDefaults = freshDefaults(channel: .dev)
        let closeService = ChannelService(stable: stable, test: test70)
        let closing = makeManager("closing", closeService, defaults: closeDefaults)
        await closing.check()
        let testFolder = test70.packageURL(in: closing.cacheURL).deletingLastPathComponent()
        check(closing.phase == .ready && closing.release == test70 && fm.fileExists(atPath: testFolder.path)
              && closeDefaults.data(forKey: releaseKey) != nil, "a downloaded test build is stored")
        closing.channel = .stable
        check(closing.release == nil && closing.downloadedPackage == nil && closing.phase == .idle
              && !closing.canInstall && !closing.canDownload, "closing the channel withdraws the test build")
        check(!fm.fileExists(atPath: testFolder.path) && closeDefaults.data(forKey: releaseKey) == nil
              && closeDefaults.string(forKey: channelKey) == "stable",
              "closing the channel removes the package and the saved record")
        check(closing.statusText == closeNotice, "closing the channel explains the withdrawal")
        clock.advance(61)
        await closing.check()
        check(closeService.flags == [.dev, .stable] && closing.release == stable && closing.channelNotice == nil,
              "the next check follows the stable channel only")
        let keepService = ChannelService(stable: released, test: test70)
        let keeping = makeManager("keeping", keepService, channel: .dev)
        await keeping.check()
        check(keeping.release == released && keeping.phase == .ready, "the stable release beats a test build of its own base")
        keeping.channel = .stable
        check(keeping.release == released && keeping.phase == .ready && keeping.downloadedPackage != nil
              && keeping.channelNotice == nil, "closing the channel leaves a stable candidate alone")
        let noticed = makeManager("noticed", ChannelService(stable: stable, test: test70), channel: .dev)
        await noticed.check()
        noticed.automaticallyChecks = false
        noticed.channel = .stable
        check(noticed.statusText == closeNotice, "the notice replaces the idle status")
        noticed.channel = .dev
        check(noticed.channelNotice == nil && noticed.statusText == "尚未检查更新", "turning the channel on again clears the notice")

        // Closing the channel stops the running download of a test build.
        let held = HeldDownloadService(release: test70)
        let holder = makeManager("held", held, channel: .dev)
        holder.automaticallyDownloads = false
        await holder.check()
        check(holder.phase == .available && holder.release == test70, "the held fixture offers a test build")
        let heldDownload = Task { @MainActor in await holder.download() }
        let heldRunning = await eventually { await held.hasStarted() }
        check(heldRunning && holder.phase == .downloading && holder.canChangeChannel, "the held download is running")
        holder.channel = .stable
        check(holder.release == nil && holder.phase == .idle && holder.downloadedPackage == nil,
              "closing the channel withdraws the test build that is downloading")
        await heldDownload.value
        let heldCancelled = await held.wasCancelled()
        check(heldCancelled && holder.phase == .idle && holder.errorMessage == nil && holder.downloadedPackage == nil,
              "the running download is cancelled without an error")

        // Switching the channel while a check runs: the old answer is dropped, the next check follows the new setting.
        let closeGate = GatedService(stable: stable, test: test70)
        let gatedClose = makeManager("gated-close", closeGate, channel: .dev)
        gatedClose.automaticallyDownloads = false
        let closeCheck = Task { @MainActor in await gatedClose.check() }
        let closeWaiting = await eventually { await closeGate.isWaiting() }
        check(closeWaiting && gatedClose.phase == .checking && !gatedClose.canChangeChannel,
              "the switch is locked while a check runs")
        gatedClose.channel = .stable
        await closeGate.open()
        await closeCheck.value
        check(gatedClose.release == nil && gatedClose.phase == .idle && gatedClose.errorMessage == nil,
              "a test answer that arrives after the channel was closed is dropped")
        clock.advance(61)
        await gatedClose.checkIfDue()
        let closeCalls = await closeGate.callCount()
        check(closeCalls == 2 && gatedClose.release == stable && gatedClose.phase == .available,
              "the next due check follows the new setting at once")
        let openGate = GatedService(stable: stable, test: test70)
        let gatedOpen = makeManager("gated-open", openGate)
        gatedOpen.automaticallyDownloads = false
        let openCheck = Task { @MainActor in await gatedOpen.check() }
        let openWaiting = await eventually { await openGate.isWaiting() }
        check(openWaiting && gatedOpen.phase == .checking, "the stable check is running")
        gatedOpen.channel = .dev
        // The check that turning the channel on starts finds the running one and ends at once.
        for _ in 0..<5 { await Task.yield() }
        await openGate.open()
        await openCheck.value
        clock.advance(61)
        await gatedOpen.checkIfDue()
        let openFound = await eventually { gatedOpen.release == test70 && gatedOpen.phase == .available }
        check(openFound, "a stable answer received after the channel was opened is dropped for a check with test builds")

        // Closing the channel while the helper prepares or while the App is about to quit cancels the installation.
        let prepInstaller = GatedInstaller()
        var prepTerminations = 0
        let preparing = makeManager("preparing", ChannelService(stable: stable, test: test70), installer: prepInstaller,
                                    channel: .dev, requestTermination: { prepTerminations += 1 })
        await preparing.check()
        check(preparing.phase == .ready && preparing.release == test70, "the test build is ready to install")
        let preparation = Task { @MainActor in await preparing.installAndRestart() }
        let prepareWaiting = await eventually { await prepInstaller.isWaiting() }
        check(prepareWaiting && preparing.phase == .preparing && !preparing.canChangeChannel,
              "the switch is locked while the installer prepares")
        preparing.channel = .stable
        await prepInstaller.open()
        await preparation.value
        check(prepTerminations == 0 && preparing.pendingInstallation == nil && preparing.phase == .idle
              && preparing.release == nil, "a preparation that ends after the channel was closed neither installs nor quits")
        let exitInstaller = FixtureInstaller()
        var exitTerminations = 0
        let exiting = makeManager("exiting", ChannelService(stable: stable, test: test70), installer: exitInstaller,
                                  channel: .dev, requestTermination: { exitTerminations += 1 })
        await exiting.check()
        await exiting.installAndRestart()
        check(exiting.phase == .waitingForExit && exiting.pendingInstallation != nil && exitTerminations == 1
              && !exiting.canChangeChannel, "a test build waits for the App to quit")
        let exitCommit = URL(fileURLWithPath: exiting.pendingInstallation!.jobPath)
            .deletingLastPathComponent().appendingPathComponent("commit.json")
        try Data("pending test commit".utf8).write(to: exitCommit)
        exiting.channel = .stable
        check(exiting.pendingInstallation == nil && exiting.phase == .idle && exiting.release == nil
              && !fm.fileExists(atPath: exitCommit.path), "closing the channel cancels the pending test installation")
        let exitLaunched = await exiting.launchPreparedInstallationAfterShutdown()
        check(exitLaunched && exitInstaller.launches == 0, "the cancelled test installation is never launched")

        // Turning the channel on checks at once, but only for an App that checks automatically.
        let switchService = ChannelService(stable: stable, test: test70)
        let switching = makeManager("switching", switchService, channel: .stable)
        switching.automaticallyDownloads = false
        await switching.check()
        check(switchService.flags == [.stable] && switching.release == stable, "the switch fixture starts on the stable channel")
        clock.advance(61)
        switching.channel = .dev
        let switched = await eventually { switchService.flags == [.stable, .dev] && switching.release == test70 }
        check(switched && switching.phase == .available, "turning the channel on looks for test builds at once")
        switching.channel = .dev
        for _ in 0..<5 { await Task.yield() }
        check(switchService.flags == [.stable, .dev], "setting the same value again does not check again")
        switching.channel = .stable
        check(switching.release == nil && switching.phase == .idle, "closing withdraws the offered test build")
        clock.advance(61)
        await switching.checkIfDue()
        check(switchService.flags == [.stable, .dev, .stable] && switching.release == stable,
              "after closing, the next due check finds the stable release again")
        let quietService = ChannelService(stable: stable, test: test70)
        let quiet = makeManager("quiet", quietService)
        quiet.automaticallyChecks = false
        quiet.channel = .dev
        for _ in 0..<5 { await Task.yield() }
        check(quietService.flags.isEmpty && quiet.prereleaseChannelActive, "with automatic checking off, nothing is checked by itself")
        await quiet.check()
        check(quietService.flags == [.dev] && quiet.release == test70, "a manual check follows the channel")

        // A saved test build comes back only while the channel is on, and never in a development preview.
        let restoreDefaults = freshDefaults(channel: .dev)
        let producer = makeManager("restore", ChannelService(stable: stable, test: test70), defaults: restoreDefaults)
        await producer.check()
        check(producer.phase == .ready && restoreDefaults.data(forKey: releaseKey) != nil, "a test build was saved")
        let restored = makeManager("restore", ChannelService(stable: stable, test: test70), defaults: restoreDefaults)
        await restored.restoreCachedRelease()
        check(restored.release == test70 && restored.phase == .ready && restored.downloadedPackage != nil,
              "the saved test build comes back while the channel is on")
        restoreDefaults.set(SoftwareUpdateChannel.stable.rawValue, forKey: channelKey)
        let orphan = makeManager("restore", ChannelService(stable: stable, test: test70), defaults: restoreDefaults)
        await orphan.restoreCachedRelease()
        check(orphan.release == nil && orphan.phase == .idle && restoreDefaults.data(forKey: releaseKey) == nil
              && !fm.fileExists(atPath: test70.packageURL(in: orphan.cacheURL).deletingLastPathComponent().path),
              "a test build saved while the channel was on is dropped when it is off")
        let previewRestoreDefaults = freshDefaults(channel: .dev)
        let previewProducer = makeManager("restore-preview", ChannelService(stable: stable, test: test70),
                                          defaults: previewRestoreDefaults)
        await previewProducer.check()
        let previewRestored = makeManager("restore-preview", ChannelService(stable: stable, test: test70),
                                          defaults: previewRestoreDefaults, version: "0.0.0", build: "1")
        await previewRestored.restoreCachedRelease()
        check(previewRestored.release == nil && previewRestoreDefaults.data(forKey: releaseKey) == nil,
              "a development preview never restores a test build")

        // After a successful check only the candidate's package folder stays; nothing else in the cache is touched.
        let hex = String(repeating: "c", count: 64)
        func plant(_ name: String, in cache: URL) throws -> URL {
            let folder = cache.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("old package".utf8).write(to: folder.appendingPathComponent("KaneoPilot.dmg"))
            return folder
        }
        let cleaning = makeManager("cleanup", ChannelService(stable: stable, test: test70), channel: .dev)
        let cache = cleaning.cacheURL
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let installedFolder = try plant("v0.1.0-\(hex)", in: cache)
        let supersededFolder = try plant("v0.2.1-test.69-\(hex)", in: cache)
        let jobFolder = try plant("install-fixture", in: cache)
        let shortFolder = try plant("v0.1.0-\(hex.prefix(63))", in: cache)
        let badTagFolder = try plant("v0.1-\(hex)", in: cache)
        let strayFile = cache.appendingPathComponent("v0.1.1-\(hex)")
        try Data("not a folder".utf8).write(to: strayFile)
        let outside = root.appendingPathComponent("channel-outside", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outside.appendingPathComponent("keep.txt"))
        let link = cache.appendingPathComponent("v0.1.2-\(hex)")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        await cleaning.check()
        check(cleaning.phase == .ready && cleaning.release == test70, "the cleanup fixture reaches a downloaded test build")
        check(!fm.fileExists(atPath: installedFolder.path) && !fm.fileExists(atPath: supersededFolder.path),
              "packages of installed and superseded versions are removed")
        check(fm.fileExists(atPath: jobFolder.path) && fm.fileExists(atPath: shortFolder.path)
              && fm.fileExists(atPath: badTagFolder.path) && fm.fileExists(atPath: strayFile.path),
              "install jobs and look-alike names are not touched")
        let linkTarget = try? fm.destinationOfSymbolicLink(atPath: link.path)
        check(linkTarget.map { URL(fileURLWithPath: $0).lastPathComponent } == "channel-outside"
              && fm.fileExists(atPath: outside.appendingPathComponent("keep.txt").path),
              "a symbolic link is not followed or removed")
        check(fm.fileExists(atPath: test70.packageURL(in: cache).path), "the candidate's package stays")
        let current = makeManager("cleanup-current", ChannelService(stable: stable), version: "0.3.0", build: "30")
        try fm.createDirectory(at: current.cacheURL, withIntermediateDirectories: true)
        let oldFolder = try plant("v0.2.0-\(hex)", in: current.cacheURL)
        let currentJob = try plant("install-fixture", in: current.cacheURL)
        await current.check()
        check(current.phase == .current && !fm.fileExists(atPath: oldFolder.path) && fm.fileExists(atPath: currentJob.path),
              "an installed version's package is removed once nothing newer exists")
    }

    // MARK: - Static update index (KP-U03)

    private struct FeedFixture {
        let index: SoftwareUpdateIndex
        let indexData: Data
        let manifests: [URL: Data]

        static func load() throws -> FeedFixture {
            guard let path = ProcessInfo.processInfo.environment["KANPILOT_UPDATE_FEED"], path.hasPrefix("/") else {
                throw SoftwareUpdateError.invalid("缺少 KANPILOT_UPDATE_FEED（共享索引夹具的绝对路径）")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let fixture = root["_fixture"] as! [String: Any]
            var manifests: [URL: Data] = [:]
            for item in fixture["test_manifests"] as! [[String: Any]] {
                let tag = item["tag_name"] as! String
                let text = item["text"] as! String
                manifests[SoftwareUpdateSource.assetURL(tag: tag, name: "manifest.json")] = Data(text.utf8)
            }
            return FeedFixture(index: try SoftwareUpdateIndex(data: data), indexData: data, manifests: manifests)
        }
    }

    private static func feedVariant(_ fixture: FeedFixture,
                                    _ change: (inout [String: Any]) -> Void) throws -> Data {
        var root = try JSONSerialization.jsonObject(with: fixture.indexData) as! [String: Any]
        change(&root)
        return try JSONSerialization.data(withJSONObject: root)
    }

    private static func changeChannel(_ root: inout [String: Any], _ name: String,
                                      _ change: (inout [String: Any]) -> Void) {
        var channels = root["channels"] as! [String: Any]
        var entry = channels[name] as! [String: Any]
        change(&entry)
        channels[name] = entry
        root["channels"] = channels
    }

    private final class FeedTransport: SoftwareUpdateTransport, @unchecked Sendable {
        var indexData: Data?
        var indexFailure: Error?
        var manifests: [URL: Data]
        var failures: [URL: Error] = [:]
        var manifestMutations: [URL: (inout Data) -> Void] = [:]
        var latestObject: [String: Any]?
        var listEntries: [Any]?
        private(set) var indexRequests = 0
        private(set) var requested: [URL] = []
        private(set) var downloads = 0
        var apiRequests: Int { requested.filter { $0.host == "api.github.com" }.count }

        init(indexData: Data? = nil, manifests: [URL: Data] = [:]) {
            self.indexData = indexData
            self.manifests = manifests
        }

        func data(from url: URL, maximumSize: Int) async throws -> Data {
            if url == SoftwareUpdateSource.updateIndexURL {
                indexRequests += 1
                if let indexFailure { throw indexFailure }
                guard let indexData else { throw SoftwareUpdateError.invalid("fixture index missing") }
                guard indexData.count <= maximumSize else {
                    throw SoftwareUpdateError.invalid("更新索引超过大小限制")
                }
                return indexData
            }
            requested.append(url)
            if let failure = failures[url] { throw failure }
            if let manifest = manifests[url] {
                var data = manifest
                manifestMutations[url]?(&data)
                return data
            }
            if url == SoftwareUpdateSource.latestURL, let latestObject { return try json(latestObject) }
            if url == SoftwareUpdateSource.releaseListURL, let listEntries {
                return try JSONSerialization.data(withJSONObject: listEntries)
            }
            throw SoftwareUpdateError.invalid("unexpected metadata URL")
        }

        func download(from url: URL, to destination: URL, expectedSize: Int64,
                      progress: @escaping @Sendable (Double) -> Void) async throws {
            downloads += 1
            throw SoftwareUpdateError.invalid("the feed transport never downloads")
        }
    }

    private final class ScriptedService: SoftwareUpdateServing, @unchecked Sendable {
        enum Outcome {
            case result(SoftwareUpdateCheckResult)
            case failure(Error)
        }

        private let lock = NSLock()
        private var outcomes: [Outcome]
        private var recorded: [SoftwareUpdateCheckRequest] = []
        private(set) var downloads = 0

        init(_ outcomes: [Outcome]) { self.outcomes = outcomes }

        var requests: [SoftwareUpdateCheckRequest] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }

        func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
            lock.lock()
            recorded.append(request)
            let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes.first
            lock.unlock()
            guard let outcome else { throw SoftwareUpdateError.transport("scripted fixture has no outcome") }
            switch outcome {
            case .result(let result): return result
            case .failure(let error): throw error
            }
        }

        func download(_ release: SoftwareRelease, cacheDirectory: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            lock.lock(); downloads += 1; lock.unlock()
            let package = release.packageURL(in: cacheDirectory)
            try FileManager.default.createDirectory(at: package.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try packageBytes.write(to: package)
            progress(1)
            return package
        }
    }

    /// First check offers a candidate, later checks fail, and a download is held so status text is observable.
    private actor HeldDownloadCandidateService: SoftwareUpdateServing {
        let release: SoftwareRelease
        let failure: SoftwareUpdateCheckFailure
        private var checks = 0
        private var started = false
        private var held: CheckedContinuation<Void, Never>?

        init(release: SoftwareRelease, failure: SoftwareUpdateCheckFailure) {
            self.release = release
            self.failure = failure
        }

        func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
            checks += 1
            if checks == 1 { return SoftwareUpdateCheckResult(candidate: release, source: .index) }
            throw failure
        }

        func download(_ release: SoftwareRelease, cacheDirectory: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            started = true
            await withCheckedContinuation { held = $0 }
            let package = release.packageURL(in: cacheDirectory)
            try FileManager.default.createDirectory(at: package.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try packageBytes.write(to: package)
            progress(1)
            return package
        }

        func hasStarted() -> Bool { started }
        func releaseDownload() { held?.resume(); held = nil }
    }

    private actor CancellingService: SoftwareUpdateServing {
        private var started = false
        func hasStarted() -> Bool { started }
        func check(_ request: SoftwareUpdateCheckRequest) async throws -> SoftwareUpdateCheckResult {
            started = true
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw SoftwareUpdateError.transport("the cancelled check must not finish")
        }
        func download(_ release: SoftwareRelease, cacheDirectory: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            throw SoftwareUpdateError.invalid("the cancelling service never downloads")
        }
    }

    /// Test-only URLProtocol responses for the real transport: statuses, headers, body bounds and redirects.
    private final class StubURLProtocolState: @unchecked Sendable {
        static let shared = StubURLProtocolState()
        private let lock = NSLock()
        private var responses: [String: (Int, [String: String], Data)] = [:]
        private var redirects: [String: URL] = [:]

        func reset() {
            lock.lock(); responses = [:]; redirects = [:]; lock.unlock()
        }
        func respond(_ url: URL, status: Int, headers: [String: String] = [:], body: Data) {
            lock.lock(); responses[url.absoluteString] = (status, headers, body); lock.unlock()
        }
        func redirect(_ url: URL, to target: URL) {
            lock.lock(); redirects[url.absoluteString] = target; lock.unlock()
        }
        func response(for url: URL) -> (Int, [String: String], Data)? {
            lock.lock(); defer { lock.unlock() }
            return responses[url.absoluteString]
        }
        func redirectTarget(for url: URL) -> URL? {
            lock.lock(); defer { lock.unlock() }
            return redirects[url.absoluteString]
        }
    }

    private final class StubURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
            }
            let state = StubURLProtocolState.shared
            if let target = state.redirectTarget(for: url) {
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": target.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                return
            }
            guard let (status, headers, body) = state.response(for: url) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static func stubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.httpShouldSetCookies = false
        return configuration
    }

    private static func invalidMessage(_ error: Error) -> String? {
        guard let updateError = error as? SoftwareUpdateError,
              case .invalid(let message) = updateError else { return nil }
        return message
    }

    /// A8: the production transport's explicit URLError mapping, redirect rule and bounded error body.
    static func transportChecks() async throws {
        let state = StubURLProtocolState.shared
        state.reset()
        defer { state.reset() }

        check(Self.invalidMessage(GitHubSoftwareUpdateTransport.mappedURLError(
            URLError(.serverCertificateUntrusted), redirectRejected: false))?.contains("证书") == true,
            "a certificate failure maps to an invalid source error")
        check(Self.invalidMessage(GitHubSoftwareUpdateTransport.mappedURLError(
            URLError(.serverCertificateHasBadDate), redirectRejected: false))?.contains("证书") == true,
            "an expired certificate maps to the same invalid source error")
        check(Self.invalidMessage(GitHubSoftwareUpdateTransport.mappedURLError(
            URLError(.timedOut), redirectRejected: true))?.contains("重定向") == true,
            "a rejected redirect wins over a URLError")
        if case .network(let code)? = GitHubSoftwareUpdateTransport.mappedURLError(
            URLError(.timedOut), redirectRejected: false) as? SoftwareUpdateError {
            check(code == .timedOut, "a connectivity failure maps to network")
        } else {
            check(false, "a connectivity failure maps to network")
        }
        check((GitHubSoftwareUpdateTransport.mappedURLError(
            URLError(.cancelled), redirectRejected: false) as? CancellationError) != nil,
            "cancellation stays cancellation")

        let redirectError = GitHubSoftwareUpdateTransport.responseError(
            status: 302, headers: [:], body: "", redirectRejected: true)!
        check(Self.invalidMessage(redirectError)?.contains("重定向") == true,
              "a rejected 302 is named as a redirect source error, not HTTP 302")
        if case .http(let status, _, _)? = GitHubSoftwareUpdateTransport.responseError(
            status: 302, headers: [:], body: "", redirectRejected: false) as? SoftwareUpdateError {
            check(status == 302, "a non-rejected 302 keeps its HTTP form")
        } else {
            check(false, "a non-rejected 302 keeps its HTTP form")
        }

        // The redirect delegate itself: foreign targets are refused, allowed ones lose credentials.
        let delegate = SoftwareUpdateRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = URLSession.shared.dataTask(with: SoftwareUpdateSource.latestURL)
        let redirectResponse = HTTPURLResponse(url: SoftwareUpdateSource.latestURL, statusCode: 302,
                                               httpVersion: "HTTP/1.1", headerFields: [:])!
        var forwarded: URLRequest?
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirectResponse,
                            newRequest: URLRequest(url: URL(string: "https://example.com/steal")!)) {
            forwarded = $0
        }
        check(forwarded == nil && delegate.wasRejected, "a foreign redirect hop is rejected")
        let allowedDelegate = SoftwareUpdateRedirectDelegate()
        var allowedRequest = URLRequest(url: SoftwareUpdateSource.assetURL(tag: "v0.6.0", name: "manifest.json"))
        allowedRequest.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        var forwardedAllowed: URLRequest?
        allowedDelegate.urlSession(session, task: task, willPerformHTTPRedirection: redirectResponse,
                                   newRequest: allowedRequest) { forwardedAllowed = $0 }
        check(forwardedAllowed != nil && forwardedAllowed?.value(forHTTPHeaderField: "Authorization") == nil,
              "an allowed redirect drops credentials")

        // A normal 200 metadata response must not be mistaken for a redirect failure.
        let successBody = Data("{\"ok\":true}".utf8)
        state.respond(SoftwareUpdateSource.latestURL, status: 200, body: successBody)
        let transport = GitHubSoftwareUpdateTransport(sessionConfiguration: { Self.stubConfiguration() })
        let successData = try await transport.data(from: SoftwareUpdateSource.latestURL, maximumSize: 1024)
        check(successData == successBody, "a normal 200 response is returned without a redirect error")

        // A real transport with injected URLProtocol: 4 KiB error body and only the allowed limit headers.
        state.respond(SoftwareUpdateSource.latestURL, status: 403,
                      headers: ["Retry-After": "30", "X-RateLimit-Remaining": "0",
                                "X-RateLimit-Reset": "1800000120", "Date": "Fri, 15 Jan 2027 08:00:00 GMT",
                                "X-Secret": "leak"],
                      body: Data(repeating: UInt8(ascii: "x"), count: 5000))
        do {
            _ = try await transport.data(from: SoftwareUpdateSource.latestURL, maximumSize: 1024)
            check(false, "a 403 response must throw")
        } catch {
            guard let updateError = error as? SoftwareUpdateError,
                  case .http(let status, let headers, let body) = updateError else {
                check(false, "a 403 response is a structured HTTP error"); return
            }
            check(status == 403 && body.utf8.count == 4096, "the 403 body is bounded to 4 KiB")
            check(Set(headers.keys) == Set(["retry-after", "x-ratelimit-remaining", "x-ratelimit-reset", "date"]),
                  "only the allowed rate-limit headers survive filtering")
        }

        state.reset()
        state.respond(SoftwareUpdateSource.latestURL, status: 200,
                      body: Data(repeating: UInt8(ascii: "y"), count: 100))
        do {
            _ = try await transport.data(from: SoftwareUpdateSource.latestURL, maximumSize: 32)
            check(false, "an oversize metadata body must throw")
        } catch {
            check(Self.invalidMessage(error)?.contains("大小限制") == true,
                  "an oversize metadata body is an invalid error")
        }

        state.reset()
        state.redirect(SoftwareUpdateSource.latestURL, to: URL(string: "https://example.com/steal")!)
        do {
            _ = try await transport.data(from: SoftwareUpdateSource.latestURL, maximumSize: 1024)
            check(false, "a rejected redirect must throw")
        } catch {
            check(Self.invalidMessage(error)?.contains("重定向") == true,
                  "a rejected redirect from the session is a redirect source error")
        }
    }

    /// A6: the shared v1 fixture drives both channels, drafts/test tags are rejected, and an index
    /// success never touches the anonymous API.
    static func staticIndexServiceChecks() async throws {
        let fixture = try FeedFixture.load()
        let clock = TestClock()
        check(fixture.index.stable?.release.tagName == "v0.6.0"
              && fixture.index.dev?.release.tagName == "v0.6.2-dev.551", "shared v1 fixture has both channel entries")
        for entry in [fixture.index.stable, fixture.index.dev].compactMap({ $0 }) {
            guard let asset = entry.manifestAsset, let data = fixture.manifests[asset.downloadURL] else {
                check(false, "shared fixture has manifest bytes for \(entry.release.tagName)"); return
            }
            check(Int64(data.count) == asset.size
                  && SoftwareUpdateIndex.sha256(data) == entry.manifestSHA256
                  && entry.sourceSHA.count == 40 && entry.manifestSHA256.count == 64
                  && entry.buildNumber > 0,
                  "shared fixture manifest size/digest/identity: \(entry.release.tagName)")
        }
        let manifests = fixture.manifests
        func service(_ feed: FeedTransport) -> GitHubSoftwareUpdateService {
            GitHubSoftwareUpdateService(transport: feed, now: { clock.now })
        }

        let stableFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let stable = try await service(stableFeed).check(
            SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
        check(stable.source == .index && stable.candidate?.tag == "v0.6.0", "stable channel reads the stable entry")
        check(stableFeed.apiRequests == 0 && stableFeed.indexRequests == 1
              && stableFeed.requested == [SoftwareUpdateSource.assetURL(tag: "v0.6.0", name: "manifest.json")],
              "index success: no anonymous API, only the winner's manifest")

        let devFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let dev = try await service(devFeed).check(
            SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.5.0")))
        check(dev.source == .index && dev.candidate?.tag == "v0.6.2-dev.551", "dev channel picks the higher entry")
        check(devFeed.apiRequests == 0, "dev index success uses no anonymous API")

        let cooledFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let cooled = try await service(cooledFeed).check(SoftwareUpdateCheckRequest(
            channel: .stable, installed: try SoftwareVersion("0.5.0"),
            apiNotBefore: clock.now.addingTimeInterval(600)))
        check(cooled.source == .index && cooled.candidate?.tag == "v0.6.0" && cooledFeed.apiRequests == 0,
              "a valid index answers during an API cooldown without probing the API")

        let currentFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let current = try await service(currentFeed).check(
            SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.6.0")))
        check(current.candidate == nil && current.source == .index && currentFeed.requested.isEmpty,
              "a not-newer index candidate never reads its manifest")

        let devCurrentFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let devCurrent = try await service(devCurrentFeed).check(
            SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.6.2-dev.551")))
        check(devCurrent.candidate == nil && devCurrentFeed.requested.isEmpty,
              "an equal dev build is no update and its manifest stays unread")

        let devNullData = try feedVariant(fixture) { root in
            var channels = root["channels"] as! [String: Any]
            channels["dev"] = NSNull()
            root["channels"] = channels
        }
        let devNull = FeedTransport(indexData: devNullData, manifests: manifests)
        let stableFallback = try await service(devNull).check(
            SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.5.0")))
        check(stableFallback.candidate?.tag == "v0.6.0", "a null dev entry leaves the stable entry usable")

        let stableNullData = try feedVariant(fixture) { root in
            var channels = root["channels"] as! [String: Any]
            channels["stable"] = NSNull()
            root["channels"] = channels
        }
        let devOnlyFeed = FeedTransport(indexData: stableNullData, manifests: manifests)
        let devOnly = try await service(devOnlyFeed).check(
            SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.5.0")))
        check(devOnly.candidate?.tag == "v0.6.2-dev.551", "a null stable entry leaves the dev entry usable")
        let stableOnNullFeed = FeedTransport(indexData: stableNullData, manifests: manifests)
        let stableOnNull = try await service(stableOnNullFeed).check(
            SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
        check(stableOnNull.candidate == nil && stableOnNull.source == .index,
              "the stable channel offers nothing when the stable entry is null")

        let extra = try feedVariant(fixture) { root in
            root["future_field"] = ["ignored": true]
            changeChannel(&root, "stable") { entry in entry["extra"] = 1 }
        }
        let extraFeed = FeedTransport(indexData: extra, manifests: manifests)
        let extraCheck = try await service(extraFeed).check(
            SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
        check(extraCheck.candidate?.tag == "v0.6.0", "unknown same-schema fields are ignored")

        let testTag = try feedVariant(fixture) { root in
            changeChannel(&root, "dev") { entry in
                var release = entry["release"] as! [String: Any]
                release["tag_name"] = "v0.6.2-test.551"
                entry["release"] = release
            }
        }
        let testTagFeed = FeedTransport(indexData: testTag, manifests: manifests)
        await rejectsAsync("index with a -test candidate") {
            _ = try await service(testTagFeed).check(
                SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.5.0")))
        }
        check(testTagFeed.apiRequests == 0, "a -test index entry never falls back to the API")
    }

    /// A7/A8: only the fallback-eligible index failures reach the fixed API once; every structural,
    /// schema, URL or manifest failure stops the check without an API, a different candidate or a download.
    @MainActor static func staticIndexFailureChecks(root: URL) async throws {
        let fixture = try FeedFixture.load()
        let clock = TestClock()
        let manifests = fixture.manifests
        func service(_ feed: FeedTransport) -> GitHubSoftwareUpdateService {
            GitHubSoftwareUpdateService(transport: feed, now: { clock.now })
        }
        let apiRelease = fixtureRelease(version: "0.9.0", build: 900)
        let apiObjects = fixtureObjects(apiRelease)
        let apiManifestURL = SoftwareUpdateSource.assetURL(tag: apiRelease.tag, name: "manifest.json")
        var apiManifests = manifests
        apiManifests[apiManifestURL] = try json(apiObjects.1)
        let failures: [(String, Error)] = [
            ("timeout", SoftwareUpdateError.network(.timedOut)),
            ("404", SoftwareUpdateError.http(status: 404, headers: [:], body: "")),
            ("403", SoftwareUpdateError.http(status: 403, headers: [:], body: "")),
            ("408", SoftwareUpdateError.http(status: 408, headers: [:], body: "")),
            ("410", SoftwareUpdateError.http(status: 410, headers: [:], body: "")),
            ("429", SoftwareUpdateError.http(status: 429, headers: [:], body: "")),
            ("500", SoftwareUpdateError.http(status: 500, headers: [:], body: ""))]
        for (label, failure) in failures {
            let feed = FeedTransport(manifests: apiManifests)
            feed.indexFailure = failure
            feed.latestObject = apiObjects.0
            feed.listEntries = [apiObjects.0]
            let result = try await service(feed).check(
                SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
            check(result.source == .api && result.candidate?.tag == "v0.9.0",
                  "index \(label) falls back once to the API candidate")
            check(feed.indexRequests == 1 && feed.apiRequests == 1,
                  "index \(label): one probe, one stable API request")
        }
        let devFeed = FeedTransport(manifests: apiManifests)
        devFeed.indexFailure = SoftwareUpdateError.network(.timedOut)
        let devRelease = fixtureRelease(version: "0.9.1-dev.901", build: 901, branch: "dev")
        let devObjects = fixtureObjects(devRelease)
        apiManifests[SoftwareUpdateSource.assetURL(tag: devRelease.tag, name: "manifest.json")] = try json(devObjects.1)
        devFeed.latestObject = apiObjects.0
        devFeed.listEntries = [devObjects.0, apiObjects.0]
        devFeed.manifests = apiManifests
        let devResult = try await service(devFeed).check(
            SoftwareUpdateCheckRequest(channel: .dev, installed: try SoftwareVersion("0.5.0")))
        check(devResult.source == .api && devResult.candidate?.tag == devRelease.tag,
              "dev fallback reads latest and the list and takes the newer release")
        check(devFeed.indexRequests == 1 && devFeed.apiRequests == 2,
              "dev fallback: one index probe and two API metadata requests")

        let both = FeedTransport(manifests: apiManifests)
        both.indexFailure = SoftwareUpdateError.network(.timedOut)
        both.failures[SoftwareUpdateSource.latestURL] = SoftwareUpdateError.http(status: 500, headers: [:], body: "")
        do {
            _ = try await service(both).check(
                SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
            check(false, "both sources failing must throw")
        } catch {
            guard let failure = error as? SoftwareUpdateCheckFailure else {
                check(false, "both sources failing reports a structured failure"); return
            }
            check(failure.fallback != nil && failure.sourceDiagnostics.count == 2
                  && failure.sourceDiagnostics[0].hasPrefix("静态索引")
                  && failure.sourceDiagnostics[1].hasPrefix("GitHub API"),
                  "both source diagnostics are kept, not overwritten")
            check(both.apiRequests == 1, "a failing API fallback is attempted exactly once")
        }

        let cancelFeed = FeedTransport()
        cancelFeed.indexFailure = CancellationError()
        do {
            _ = try await service(cancelFeed).check(
                SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
            check(false, "cancellation must propagate")
        } catch {
            check(error is CancellationError && cancelFeed.apiRequests == 0,
                  "cancellation never starts the API fallback")
        }

        let blocked = FeedTransport()
        blocked.indexFailure = SoftwareUpdateError.network(.timedOut)
        do {
            _ = try await service(blocked).check(SoftwareUpdateCheckRequest(
                channel: .stable, installed: try SoftwareVersion("0.5.0"),
                apiNotBefore: clock.now.addingTimeInterval(300)))
            check(false, "a cooled-down API must not answer the fallback")
        } catch {
            guard let failure = error as? SoftwareUpdateCheckFailure else {
                check(false, "cooled-down fallback reports a structured failure"); return
            }
            check(failure.skippedFallback && failure.apiNotBefore != nil && blocked.apiRequests == 0,
                  "an active API cooldown skips the probe and keeps the index error")
        }

        // Structural and schema failures never fall back.
        let bodyTooLong = String(repeating: "中", count: 6000)
        // JSONSerialization renders Swift Double 1.0 as "1"; build the real raw 1.0 payload by bytes.
        let rawIndexText = String(decoding: fixture.indexData, as: UTF8.self)
        let schemaFloatOneText = rawIndexText.replacingOccurrences(
            of: "\"schema_version\": 1", with: "\"schema_version\": 1.0")
        check(schemaFloatOneText.contains("\"schema_version\": 1.0"),
              "the raw schema-version 1.0 payload is really constructed")
        let schemaFloatOneData = Data(schemaFloatOneText.utf8)
        let variants: [(String, Data)] = [
            ("bad json", Data("{".utf8)),
            ("schema bool", try feedVariant(fixture) { $0["schema_version"] = true }),
            ("schema float", try feedVariant(fixture) { $0["schema_version"] = 1.5 }),
            ("schema float one", schemaFloatOneData),
            ("schema 2", try feedVariant(fixture) { $0["schema_version"] = 2 }),
            ("repository", try feedVariant(fixture) { $0["repository"] = "Other/Repo" }),
            ("generated_at", try feedVariant(fixture) { $0["generated_at"] = "2026-12-07 02:30:00" }),
            ("generated_at calendar", try feedVariant(fixture) { $0["generated_at"] = "2026-99-99T99:99:99Z" }),
            ("channels missing", try feedVariant(fixture) { root in
                var channels = root["channels"] as! [String: Any]
                channels.removeValue(forKey: "dev")
                root["channels"] = channels
            }),
            ("both null", try feedVariant(fixture) { root in
                root["channels"] = ["stable": NSNull(), "dev": NSNull()]
            }),
            ("stable tag shape", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["tag_name"] = "v0.6.0-dev.1"
                    entry["release"] = release
                }
            }),
            ("dev tag shape", try feedVariant(fixture) { root in
                changeChannel(&root, "dev") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["tag_name"] = "v0.6.2"
                    entry["release"] = release
                }
            }),
            ("draft", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["draft"] = true
                    entry["release"] = release
                }
            }),
            ("stable prerelease", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["prerelease"] = true
                    entry["release"] = release
                }
            }),
            ("foreign page", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["html_url"] = "https://github.com/other/repo/releases/tag/v0.6.0"
                    entry["release"] = release
                }
            }),
            ("long body", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["body"] = bodyTooLong
                    entry["release"] = release
                }
            }),
            ("three assets", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    release["assets"] = Array((release["assets"] as! [[String: Any]]).prefix(3))
                    entry["release"] = release
                }
            }),
            ("duplicate asset", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    var assets = release["assets"] as! [[String: Any]]
                    assets[1]["name"] = assets[0]["name"]
                    release["assets"] = assets
                    entry["release"] = release
                }
            }),
            ("foreign asset url", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    var assets = release["assets"] as! [[String: Any]]
                    assets[0]["browser_download_url"] = "https://example.com/file"
                    release["assets"] = assets
                    entry["release"] = release
                }
            }),
            ("zero asset size", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    var assets = release["assets"] as! [[String: Any]]
                    assets[0]["size"] = 0
                    release["assets"] = assets
                    entry["release"] = release
                }
            }),
            ("bool asset size", try feedVariant(fixture) { root in
                changeChannel(&root, "stable") { entry in
                    var release = entry["release"] as! [String: Any]
                    var assets = release["assets"] as! [[String: Any]]
                    assets[0]["size"] = true
                    release["assets"] = assets
                    entry["release"] = release
                }
            }),
            ("oversize index", Data(repeating: 32, count: SoftwareUpdateSource.indexLimit + 1))]
        for (label, data) in variants {
            let feed = FeedTransport(indexData: data, manifests: manifests)
            do {
                _ = try await service(feed).check(
                    SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
                check(false, "invalid index must fail: \(label)")
            } catch {
                check(feed.apiRequests == 0 && feed.requested.isEmpty,
                      "invalid index stops before the API and any manifest: \(label)")
            }
        }

        // Transport-level certificate, redirect and oversize failures are never a fallback reason.
        let nonFallback: [(String, Error)] = [
            ("certificate", SoftwareUpdateError.invalid("更新来源证书校验失败")),
            ("redirect", SoftwareUpdateError.invalid("更新来源重定向不符合白名单")),
            ("oversize", SoftwareUpdateError.invalid("更新索引超过 512 KiB")),
            ("302", SoftwareUpdateError.http(status: 302, headers: [:], body: ""))]
        for (label, failure) in nonFallback {
            let feed = FeedTransport(manifests: apiManifests)
            feed.indexFailure = failure
            feed.latestObject = apiObjects.0
            do {
                _ = try await service(feed).check(
                    SoftwareUpdateCheckRequest(channel: .stable, installed: try SoftwareVersion("0.5.0")))
                check(false, "non-fallback index error must fail: \(label)")
            } catch {
                check(feed.apiRequests == 0, "an invalid index never reaches the API: \(label)")
            }
        }

        // Manifest size, digest and channel failures stay on the index source with no fallback.
        let sizeData = try feedVariant(fixture) { root in
            changeChannel(&root, "stable") { entry in
                var release = entry["release"] as! [String: Any]
                var assets = release["assets"] as! [[String: Any]]
                for index in assets.indices where assets[index]["name"] as? String == "manifest.json" {
                    assets[index]["size"] = (assets[index]["size"] as! Int) + 1
                }
                release["assets"] = assets
                entry["release"] = release
            }
        }
        let digestFeed = FeedTransport(indexData: fixture.indexData, manifests: manifests)
        let stableManifestURL = SoftwareUpdateSource.assetURL(tag: "v0.6.0", name: "manifest.json")
        digestFeed.manifestMutations[stableManifestURL] = { data in
            if !data.isEmpty { data[0] = data[0] &+ 1 }
        }
        var badDevManifest = try JSONSerialization.jsonObject(
            with: manifests[SoftwareUpdateSource.assetURL(tag: "v0.6.2-dev.551", name: "manifest.json")]!) as! [String: Any]
        badDevManifest["channel"] = "stable"
        var mismatchManifests = manifests
        mismatchManifests[SoftwareUpdateSource.assetURL(tag: "v0.6.2-dev.551", name: "manifest.json")] =
            try JSONSerialization.data(withJSONObject: badDevManifest)
        let wrongSource = try feedVariant(fixture) { root in
            changeChannel(&root, "stable") { entry in entry["source_sha"] = String(repeating: "b", count: 40) }
        }
        let wrongBuild = try feedVariant(fixture) { root in
            changeChannel(&root, "stable") { entry in entry["build_number"] = 501 }
        }
        let manifestCases: [(String, FeedTransport, SoftwareUpdateChannel)] = [
            ("manifest size", FeedTransport(indexData: sizeData, manifests: manifests), .stable),
            ("manifest digest", digestFeed, .stable),
            ("manifest channel", FeedTransport(indexData: fixture.indexData, manifests: mismatchManifests), .dev),
            ("index source sha", FeedTransport(indexData: wrongSource, manifests: manifests), .stable),
            ("index build number", FeedTransport(indexData: wrongBuild, manifests: manifests), .stable)]
        for (label, feed, channel) in manifestCases {
            do {
                _ = try await service(feed).check(
                    SoftwareUpdateCheckRequest(channel: channel, installed: try SoftwareVersion("0.5.0")))
                check(false, "manifest failure must stop the check: \(label)")
            } catch {
                guard let failure = error as? SoftwareUpdateCheckFailure else {
                    check(false, "manifest failure is structured: \(label)"); return
                }
                check(failure.primary.source == .manifest && feed.apiRequests == 0,
                      "manifest failure never falls back to the API: \(label)")
            }
        }
        let downloadGuard = ScriptedService([.failure(SoftwareUpdateCheckFailure(
            primary: .init(source: .manifest, kind: .invalid, status: nil, notBefore: nil,
                           detail: "更新清单摘要与索引不一致", allowsFallback: false),
            fallback: nil, apiNotBefore: nil, skippedFallback: false))])
        let suite = "local.kaneopilot.update-index-failure.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = SoftwareUpdateManager(service: downloadGuard, installer: FixtureInstaller(),
            defaults: defaults, currentVersion: "0.5.0", currentBuild: "5",
            targetURL: root.appendingPathComponent("index-failure/KaneoPilot.app"),
            cacheURL: root.appendingPathComponent("index-failure"), allowsNetwork: true,
            now: { clock.now }, requestTermination: { })
        await manager.check()
        check(manager.release == nil && manager.errorMessage != nil && downloadGuard.downloads == 0,
              "a failed check never starts an automatic download")
        manager.stop()
    }

    /// A9: rate-limit classification, recovery-time correction and the persisted schedules.
    @MainActor static func staticIndexSchedulingChecks(root: URL) async throws {
        let clock = TestClock()
        let moment = clock.now
        func httpDate(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return formatter.string(from: date)
        }
        func failure(_ apiError: SoftwareUpdateError, channel: SoftwareUpdateChannel = .stable,
                     installed: String = "0.5.0") async throws -> SoftwareUpdateCheckFailure {
            let feed = FeedTransport()
            feed.indexFailure = SoftwareUpdateError.network(.timedOut)
            feed.failures[SoftwareUpdateSource.latestURL] = apiError
            do {
                _ = try await GitHubSoftwareUpdateService(transport: feed, now: { clock.now })
                    .check(SoftwareUpdateCheckRequest(channel: channel, installed: try SoftwareVersion(installed)))
                throw SoftwareUpdateError.invalid("expected the API to fail")
            } catch let failure as SoftwareUpdateCheckFailure {
                return failure
            } catch {
                throw error
            }
        }

        let reset = Int(moment.addingTimeInterval(120).timeIntervalSince1970)
        let primary = try await failure(.http(status: 403, headers: [
            "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(reset), "date": httpDate(moment)],
            body: #"{"message":"API rate limit exceeded"}"#))
        check(primary.fallback?.kind == .rateLimited && primary.apiNotBefore == moment.addingTimeInterval(125),
              "403 with Remaining=0 is a primary limit and reset+5s is the recovery")
        let corrected = try await failure(.http(status: 403, headers: [
            "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(reset),
            "date": httpDate(moment.addingTimeInterval(30))], body: ""))
        check(corrected.apiNotBefore == moment.addingTimeInterval(155),
              "the server Date offset corrects an absolute reset time")

        let secondary = try await failure(.http(status: 403, headers: ["retry-after": "30"], body: ""))
        check(secondary.fallback?.kind == .secondaryRateLimit
              && secondary.apiNotBefore == moment.addingTimeInterval(60),
              "403 with Retry-After is a secondary limit and the 60-second persisted minimum applies")
        let secondaryBody = try await failure(.http(status: 403, headers: [:],
                                                    body: #"{"message":"You have exceeded a secondary rate limit"}"#))
        check(secondaryBody.fallback?.kind == .secondaryRateLimit, "explicit secondary-limit JSON is recognised")
        let bodyOnly = try await failure(.http(status: 403, headers: [:],
                                               body: #"{"message":"API rate limit exceeded"}"#))
        check(bodyOnly.fallback?.kind == .rateLimited && bodyOnly.apiNotBefore == moment.addingTimeInterval(900),
              "the explicit rate-limit body alone is a primary limit with the fifteen-minute pause")
        let limited = try await failure(.http(status: 429, headers: [:], body: ""))
        check(limited.fallback?.kind == .secondaryRateLimit && limited.fallback?.notBefore == nil
              && limited.apiNotBefore == moment.addingTimeInterval(900),
              "429 without a valid time hides the clock but still pauses the API for fifteen minutes")
        let retryDate = try await failure(.http(status: 429,
                                                headers: ["retry-after": httpDate(moment.addingTimeInterval(90))],
                                                body: ""))
        check(retryDate.apiNotBefore == moment.addingTimeInterval(95), "an HTTP-date Retry-After is accepted")
        let denied = try await failure(.http(status: 403, headers: [:], body: "Forbidden"))
        check(denied.fallback?.kind == .accessDenied && denied.apiNotBefore == nil,
              "a plain 403 is access denied, never a quota limit")
        let expired = try await failure(.http(status: 403, headers: [
            "x-ratelimit-remaining": "0",
            "x-ratelimit-reset": String(Int(moment.addingTimeInterval(-30).timeIntervalSince1970))], body: ""))
        check(expired.fallback?.notBefore == nil && expired.apiNotBefore == moment.addingTimeInterval(900),
              "an expired reset time hides the clock and falls back to the fifteen-minute pause")
        let invalid = try await failure(.http(status: 403, headers: [
            "x-ratelimit-remaining": "0", "x-ratelimit-reset": "soon"], body: ""))
        check(invalid.fallback?.notBefore == nil && invalid.apiNotBefore == moment.addingTimeInterval(900),
              "an invalid reset time hides the clock and falls back to the fifteen-minute pause")
        let both = try await failure(.http(status: 403, headers: [
            "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(reset), "retry-after": "300"], body: ""))
        check(both.apiNotBefore == moment.addingTimeInterval(305), "the later of several limits wins")
        let short = try await failure(.http(status: 429, headers: ["retry-after": "1"], body: ""))
        check(short.apiNotBefore == moment.addingTimeInterval(60), "a short wait is clamped to 60 s")
        let long = try await failure(.http(status: 429, headers: ["retry-after": "200000"], body: ""))
        check(long.apiNotBefore == moment.addingTimeInterval(24 * 3600), "a long wait is clamped to 24 h")

        // Manager schedules.
        let release = fixtureRelease(version: "0.9.0", build: 900)
        let success = SoftwareUpdateCheckResult(candidate: release, source: .index)
        let unavailable = SoftwareUpdateCheckFailure(
            primary: .init(source: .api, kind: .unavailable, status: nil, notBefore: nil,
                           detail: "更新来源暂不可用", allowsFallback: true),
            fallback: nil, apiNotBefore: nil, skippedFallback: false)
        func makeManager(_ name: String, _ service: any SoftwareUpdateServing,
                         defaults: UserDefaults? = nil,
                         version: String = "0.5.0", build: String = "5") -> SoftwareUpdateManager {
            SoftwareUpdateManager(service: service, installer: FixtureInstaller(),
                defaults: defaults ?? UserDefaults(suiteName: "local.kaneopilot.update-schedule-\(UUID().uuidString)")!,
                currentVersion: version, currentBuild: build,
                targetURL: root.appendingPathComponent("schedule-\(name)/KaneoPilot.app"),
                cacheURL: root.appendingPathComponent("schedule-\(name)"), allowsNetwork: true,
                now: { clock.now }, requestTermination: { })
        }

        let successService = ScriptedService([.result(success)])
        let successManager = makeManager("success", successService)
        successManager.automaticallyDownloads = false
        await successManager.check()
        check(successManager.nextAutomaticCheckAt == clock.now.addingTimeInterval(SoftwareUpdateManager.checkInterval),
              "a successful check schedules the next one six hours later")
        check(successService.requests.count == 1, "the first check ran once")
        await successManager.check()
        check(successService.requests.count == 1, "a second manual check inside 60 s is refused")
        clock.advance(60)
        await successManager.check()
        check(successService.requests.count == 2, "the 60-second manual gate opens exactly at 60 s")
        successManager.stop()

        let failureService = ScriptedService([.failure(unavailable), .result(success), .result(success)])
        let failureManager = makeManager("failure", failureService)
        failureManager.automaticallyDownloads = false
        await failureManager.check()
        check(failureManager.nextAutomaticCheckAt == clock.now.addingTimeInterval(SoftwareUpdateManager.failureRetryInterval),
              "a complete failure retries after fifteen minutes, not six hours")
        clock.advance(SoftwareUpdateManager.failureRetryInterval - 1)
        await failureManager.checkIfDue()
        check(failureService.requests.count == 1, "the failure retry is not due early")
        clock.advance(2)
        await failureManager.checkIfDue()
        check(failureService.requests.count == 2 && failureManager.phase == .available,
              "the failure retry runs at fifteen minutes and can recover")
        failureManager.stop()

        // Persistence: the cooldown, the manual gate and the next automatic time survive a restart.
        let suite = "local.kaneopilot.update-schedule-persist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = clock.now
        let rateLimited = SoftwareUpdateCheckFailure(
            primary: .init(source: .index, kind: .unavailable, status: nil, notBefore: nil,
                           detail: "更新来源暂时无法连接", allowsFallback: true),
            fallback: .init(source: .api, kind: .rateLimited, status: 403,
                            notBefore: started.addingTimeInterval(300), detail: "GitHub API 请求额度已用完",
                            allowsFallback: true),
            apiNotBefore: started.addingTimeInterval(300), skippedFallback: false)
        let persistService = ScriptedService([.failure(rateLimited)])
        let first = makeManager("persist-a", persistService, defaults: defaults)
        await first.check()
        check(first.apiNotBefore == started.addingTimeInterval(300)
              && first.nextManualCheckAt == started.addingTimeInterval(60)
              && first.nextAutomaticCheckAt == started.addingTimeInterval(900),
              "the rate-limit cooldown and both schedules are persisted")
        let restarted = makeManager("persist-b", ScriptedService([.result(success)]), defaults: defaults)
        check(restarted.apiNotBefore == started.addingTimeInterval(300)
              && restarted.nextManualCheckAt == started.addingTimeInterval(60),
              "a restarted App reads the persisted cooldown and gate")
        // This fixture checks that an index refresh succeeds during the cooldown; keep it on .available.
        restarted.automaticallyDownloads = false
        clock.advance(61)
        await restarted.check()
        check(restarted.phase == .available && restarted.apiNotBefore == started.addingTimeInterval(300),
              "an index success is allowed during the API cooldown and keeps it")
        restarted.stop()
        first.stop()

        // An API success clears the cooldown; index success must not.
        let clearSuite = "local.kaneopilot.update-schedule-clear.\(UUID().uuidString)"
        let clearDefaults = UserDefaults(suiteName: clearSuite)!
        defer { clearDefaults.removePersistentDomain(forName: clearSuite) }
        clearDefaults.set(clock.now.addingTimeInterval(300), forKey: "softwareUpdate.apiNotBefore")
        let clearService = ScriptedService([.result(SoftwareUpdateCheckResult(candidate: release, source: .api))])
        let clearManager = makeManager("clear", clearService, defaults: clearDefaults)
        await clearManager.check()
        check(clearManager.apiNotBefore == nil && clearService.requests.first?.apiNotBefore != nil,
              "an API success clears the cooldown it was given")
        clearManager.stop()

        func rateLimit(at date: Date) -> SoftwareUpdateCheckFailure {
            SoftwareUpdateCheckFailure(
                primary: .init(source: .index, kind: .unavailable, status: nil, notBefore: nil,
                               detail: "更新来源暂时无法连接", allowsFallback: true),
                fallback: .init(source: .api, kind: .rateLimited, status: 403, notBefore: date,
                                detail: "GitHub API 请求额度已用完", allowsFallback: true),
                apiNotBefore: date, skippedFallback: false)
        }
        let nearNow = clock.now
        let nearManager = makeManager("clamp-min", ScriptedService([.failure(rateLimit(at: nearNow.addingTimeInterval(1)))]))
        await nearManager.check()
        check(nearManager.apiNotBefore == nearNow.addingTimeInterval(SoftwareUpdateManager.minimumWait),
              "a too-short API pause is extended to the 60-second minimum")
        nearManager.stop()
        let farNow = clock.now
        let farManager = makeManager("clamp-max",
                                     ScriptedService([.failure(rateLimit(at: farNow.addingTimeInterval(100_000)))]))
        await farManager.check()
        check(farManager.apiNotBefore == farNow.addingTimeInterval(SoftwareUpdateManager.maximumWait),
              "an excessive API pause is capped at 24 hours")
        farManager.stop()

        // Persisted waits are re-clamped on start: expired values clear, future values are bounded.
        let staleSuite = "local.kaneopilot.update-schedule-stale.\(UUID().uuidString)"
        let staleDefaults = UserDefaults(suiteName: staleSuite)!
        defer { staleDefaults.removePersistentDomain(forName: staleSuite) }
        staleDefaults.set(clock.now.addingTimeInterval(-10), forKey: "softwareUpdate.nextManualCheckAt")
        staleDefaults.set(clock.now.addingTimeInterval(-10), forKey: "softwareUpdate.apiNotBefore")
        let staleManager = makeManager("init-stale", ScriptedService([.result(success)]), defaults: staleDefaults)
        check(staleManager.nextManualCheckAt == nil && staleManager.apiNotBefore == nil,
              "expired persisted waits are cleared on start")
        check(staleDefaults.object(forKey: "softwareUpdate.nextManualCheckAt") == nil
              && staleDefaults.object(forKey: "softwareUpdate.apiNotBefore") == nil,
              "cleared waits are removed from the defaults")
        staleManager.stop()

        let boundedSuite = "local.kaneopilot.update-schedule-bounded.\(UUID().uuidString)"
        let boundedDefaults = UserDefaults(suiteName: boundedSuite)!
        defer { boundedDefaults.removePersistentDomain(forName: boundedSuite) }
        let boundedStart = clock.now
        boundedDefaults.set(boundedStart.addingTimeInterval(100_000), forKey: "softwareUpdate.nextManualCheckAt")
        boundedDefaults.set(boundedStart.addingTimeInterval(100_000), forKey: "softwareUpdate.apiNotBefore")
        let boundedManager = makeManager("init-bounded", ScriptedService([.result(success)]), defaults: boundedDefaults)
        check(boundedManager.nextManualCheckAt == boundedStart.addingTimeInterval(SoftwareUpdateManager.maximumWait)
              && boundedManager.apiNotBefore == boundedStart.addingTimeInterval(SoftwareUpdateManager.maximumWait),
              "future persisted waits are capped at 24 hours on start")
        boundedManager.stop()

        // Old installs have neither next* key: the first due time derives from the last success/attempt.
        let successOnlySuite = "local.kaneopilot.update-schedule-migrate-ok.\(UUID().uuidString)"
        let successOnlyDefaults = UserDefaults(suiteName: successOnlySuite)!
        defer { successOnlyDefaults.removePersistentDomain(forName: successOnlySuite) }
        let successOnlyAt = clock.now.addingTimeInterval(-3600)
        successOnlyDefaults.set(successOnlyAt, forKey: "softwareUpdate.lastCheckedAt")
        let successOnlyService = ScriptedService([.result(success)])
        let successOnly = makeManager("migrate-ok", successOnlyService, defaults: successOnlyDefaults)
        check(successOnly.nextAutomaticCheckAt == successOnlyAt.addingTimeInterval(SoftwareUpdateManager.checkInterval)
              && successOnly.nextManualCheckAt == nil,
              "a recent old success stays on the six-hour cadence")
        await successOnly.checkIfDue()
        check(successOnlyService.requests.isEmpty, "the migrated success is not due yet")
        successOnly.stop()

        let attemptOnlySuite = "local.kaneopilot.update-schedule-migrate-due.\(UUID().uuidString)"
        let attemptOnlyDefaults = UserDefaults(suiteName: attemptOnlySuite)!
        defer { attemptOnlyDefaults.removePersistentDomain(forName: attemptOnlySuite) }
        attemptOnlyDefaults.set(clock.now.addingTimeInterval(-7 * 3600), forKey: "softwareUpdate.lastAttemptAt")
        let attemptOnlyService = ScriptedService([.result(success)])
        let attemptOnly = makeManager("migrate-due", attemptOnlyService, defaults: attemptOnlyDefaults)
        await attemptOnly.checkIfDue()
        check(attemptOnlyService.requests.count == 1,
              "an old attempt without the new keys is due and runs once")
        attemptOnly.stop()
    }

    /// A10: failures never overwrite the last success, keep the candidate/package, and cancellation or
    /// a stale channel answer cannot write the new state.
    @MainActor static func staticIndexStateChecks(root: URL) async throws {
        let clock = TestClock()
        let newer = fixtureRelease(version: "0.6.0", build: 60)
        let failure = SoftwareUpdateCheckFailure(
            primary: .init(source: .api, kind: .unavailable, status: nil, notBefore: nil,
                           detail: "更新来源暂不可用", allowsFallback: true),
            fallback: nil, apiNotBefore: nil, skippedFallback: false)

        func makeManager(_ name: String, _ service: any SoftwareUpdateServing,
                         installer: any SoftwareUpdateInstalling = FixtureInstaller(),
                         version: String = "0.1.0") -> SoftwareUpdateManager {
            let suite = "local.kaneopilot.update-state-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            return SoftwareUpdateManager(service: service, installer: installer,
                defaults: defaults, currentVersion: version, currentBuild: "10",
                targetURL: root.appendingPathComponent("state-\(name)/KaneoPilot.app"),
                cacheURL: root.appendingPathComponent("state-\(name)", isDirectory: true),
                allowsNetwork: true, now: { clock.now }, requestTermination: { })
        }

        // Previously current, then a failed check: the old success time stays and is named.
        let currentService = ScriptedService([.result(SoftwareUpdateCheckResult(candidate: nil, source: .index)),
                                              .failure(failure)])
        let current = makeManager("current", currentService, version: "0.6.0")
        await current.check()
        let successAt = current.lastCheckedAt
        check(current.phase == .current && successAt != nil, "the first check is a successful current state")
        clock.advance(61)
        await current.check()
        check(current.phase == .current && current.lastCheckedAt == successAt
              && current.statusText.contains("本次检查失败，上次成功检查")
              && current.errorMessage?.contains("检查更新失败") == true,
              "a later failure keeps and names the previous success instead of claiming current")
        current.stop()

        // Previously available, then a failure: the candidate and its note survive, no auto download.
        let availableService = ScriptedService([.result(SoftwareUpdateCheckResult(candidate: newer, source: .index)),
                                                .failure(failure)])
        let available = makeManager("available", availableService)
        available.automaticallyDownloads = false
        await available.check()
        check(available.release == newer && available.phase == .available, "the candidate is offered first")
        clock.advance(61)
        await available.check()
        check(available.release == newer && available.phase == .available
              && available.downloadedPackage == nil && availableService.downloads == 0
              && available.statusText.contains("上次检查发现的版本"),
              "a failed check keeps the last candidate and never downloads it as new")
        available.stop()

        // Previously ready, then a failure: the verified package stays installable.
        let readyService = ScriptedService([.result(SoftwareUpdateCheckResult(candidate: newer, source: .index)),
                                            .failure(failure)])
        let ready = makeManager("ready", readyService)
        await ready.check()
        check(ready.phase == .ready && ready.canInstall && ready.downloadedPackage != nil,
              "the automatic flow reaches a verified package")
        let package = ready.downloadedPackage!
        let packageExists = FileManager.default.fileExists(atPath: package.path)
        clock.advance(61)
        await ready.check()
        check(ready.phase == .ready && ready.canInstall && ready.downloadedPackage == package
              && FileManager.default.fileExists(atPath: package.path) && packageExists,
              "a failure after ready keeps the verified package installable")
        ready.stop()

        // A first failure with no previous success must not read as "尚未检查更新".
        let firstFailureService = ScriptedService([.failure(failure)])
        let firstFailure = makeManager("first-failure", firstFailureService)
        await firstFailure.check()
        check(firstFailure.phase == .idle && firstFailure.checkFailed && firstFailure.lastCheckedAt == nil
              && firstFailure.statusText == "本次检查失败，尚未成功检查过"
              && firstFailure.automaticRetryAt != nil,
              "a first check failure names itself instead of saying it never checked")
        firstFailure.stop()

        // The same identity with changed notes keeps the downloaded, verified package.
        func withNotes(_ release: SoftwareRelease, _ notes: String) -> SoftwareRelease {
            SoftwareRelease(version: release.version, tag: release.tag, sourceSHA: release.sourceSHA,
                            buildNumber: release.buildNumber, name: release.name, size: release.size,
                            sha256: release.sha256, signatureSHA256: release.signatureSHA256,
                            downloadURL: release.downloadURL, pageURL: release.pageURL, notes: notes,
                            channel: release.channel, branch: release.branch)
        }
        let notesService = ScriptedService([
            .result(SoftwareUpdateCheckResult(candidate: newer, source: .index)),
            .result(SoftwareUpdateCheckResult(candidate: withNotes(newer, "新的公开说明，仅正文变化"), source: .index))])
        let notesManager = makeManager("notes", notesService)
        await notesManager.check()
        let verifiedPackage = notesManager.downloadedPackage
        check(notesManager.phase == .ready && verifiedPackage != nil && notesService.downloads == 1,
              "the notes fixture reaches a verified package")
        clock.advance(61)
        await notesManager.check()
        check(notesManager.phase == .ready && notesManager.downloadedPackage == verifiedPackage
              && notesManager.release?.notes == "新的公开说明，仅正文变化" && notesService.downloads == 1,
              "an identity-equal candidate with new notes stays ready and does not download again")
        notesManager.stop()

        // Narrowing the channel clears a failure that belonged to the withdrawn candidate.
        let discardCandidate = fixtureRelease(version: "0.6.0-dev.60", build: 60, branch: "dev")
        let discardService = ScriptedService([
            .result(SoftwareUpdateCheckResult(candidate: discardCandidate, source: .index)),
            .failure(failure)])
        let discardManager = makeManager("discard", discardService)
        await discardManager.check()
        check(discardManager.phase == .ready, "the discard fixture reaches a ready dev candidate")
        clock.advance(61)
        await discardManager.check()
        check(discardManager.checkFailed && !discardManager.checkDiagnostics.isEmpty,
              "the discard fixture records a failed refresh")
        discardManager.channel = .stable
        check(!discardManager.checkFailed && discardManager.checkDiagnostics.isEmpty
              && discardManager.errorMessage == nil && discardManager.release == nil,
              "narrowing the channel clears the failure tied to the withdrawn candidate")
        discardManager.stop()

        // A failure kept next to a candidate must not hide later download/prepare/exit status.
        let statusService = HeldDownloadCandidateService(release: newer, failure: failure)
        let gatedInstaller = GatedInstaller()
        let statusManager = makeManager("status-after-failure", statusService, installer: gatedInstaller)
        statusManager.automaticallyDownloads = false
        await statusManager.check()
        check(statusManager.phase == .available, "the status fixture offers the candidate first")
        clock.advance(61)
        await statusManager.check()
        check(statusManager.phase == .available && statusManager.checkFailed
              && statusManager.statusText.contains("上次检查发现的版本"),
              "the status fixture keeps the candidate after a failed refresh")
        let statusDownload = Task { @MainActor in await statusManager.download() }
        var downloadStarted = false
        for _ in 0..<200 {
            downloadStarted = await statusService.hasStarted()
            if downloadStarted { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(downloadStarted && statusManager.phase == .downloading
              && statusManager.statusText.contains("正在下载")
              && !statusManager.statusText.contains("本次检查失败"),
              "download progress replaces the previous check failure text")
        await statusService.releaseDownload()
        await statusDownload.value
        check(statusManager.phase == .ready && !statusManager.statusText.contains("本次检查失败"),
              "the ready text is not overridden by the earlier failure")
        let statusInstall = Task { @MainActor in await statusManager.installAndRestart() }
        var preparing = false
        for _ in 0..<200 {
            preparing = await gatedInstaller.isWaiting()
            if preparing { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(preparing && statusManager.phase == .preparing
              && statusManager.statusText.contains("正在校验并准备安装")
              && !statusManager.statusText.contains("本次检查失败"),
              "preparing status is not overridden by the earlier failure")
        await gatedInstaller.open()
        await statusInstall.value
        check(statusManager.phase == .waitingForExit
              && statusManager.statusText.contains("正在保存草稿并安全退出")
              && !statusManager.statusText.contains("本次检查失败"),
              "exit status is not overridden by the earlier failure")
        statusManager.stop()

        // Narrowing without a prerelease candidate still clears the previous check failure.
        let noCandidateService = ScriptedService([.failure(failure)])
        let noCandidate = makeManager("narrow-no-candidate", noCandidateService)
        await noCandidate.check()
        check(noCandidate.phase == .idle && noCandidate.checkFailed
              && !noCandidate.checkDiagnostics.isEmpty && noCandidate.errorMessage != nil,
              "the no-candidate fixture records a failed first check")
        noCandidate.channel = .stable
        check(!noCandidate.checkFailed && noCandidate.checkDiagnostics.isEmpty
              && noCandidate.errorMessage == nil,
              "narrowing without a prerelease candidate clears the failure and diagnostics")
        noCandidate.stop()

        // Cancellation: no error, no phase change, no schedule rewrite.
        let cancellingService = CancellingService()
        let cancelling = makeManager("cancel", cancellingService)
        let checkTask = Task { @MainActor in await cancelling.check() }
        var started = false
        for _ in 0..<200 {
            started = await cancellingService.hasStarted()
            if started { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        checkTask.cancel()
        await checkTask.value
        check(started && cancelling.errorMessage == nil && cancelling.phase == .idle,
              "a cancelled check is not reported as a network failure")
        cancelling.stop()
    }

    static func installerHandshakeChecks(root: URL) async throws {
        let helperSource = """
        import json, os, signal, sys, time
        from pathlib import Path
        job_path = Path(sys.argv[sys.argv.index('--job') + 1])
        root = job_path.parent
        job = json.loads(job_path.read_text())
        def result(value):
            temporary = root / 'result.tmp'
            temporary.write_text(json.dumps(value))
            temporary.replace(root / 'result.json')
        if job['mode'] == 'fail':
            result({'status':'failed', 'error':'fixture refused install'})
            sys.exit(2)
        if job['mode'] == 'cancel':
            def cancelled(signum, frame):
                (root / 'terminated').write_text('only this helper')
                sys.exit(0)
            signal.signal(signal.SIGTERM, cancelled)
            (root / 'started').write_text(str(os.getpid()))
            while True:
                time.sleep(0.02)
        result({'status':'waiting_for_exit'})
        for _ in range(250):
            if (root / 'commit.json').exists():
                (root / 'observed.json').write_text((root / 'commit.json').read_text())
                sys.exit(0)
            time.sleep(0.02)
        sys.exit(3)
        """
        guard let realPython = PythonRuntime.resolve() else {
            throw SoftwareUpdateError.invalid("夹具需要 KANPILOT_PYTHON 指向一个 Python 解释器")
        }
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let installer = BundledSoftwareUpdateInstaller(helperURL: nil, pythonURL: nil)
        let pid = ProcessInfo.processInfo.processIdentifier
        for mode in ["ready", "fail", "cancel"] {
            let folder = root.appendingPathComponent("handshake-\(mode)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let helper = folder.appendingPathComponent("installer.py")
            let job = folder.appendingPathComponent("job.json")
            try Data(helperSource.utf8).write(to: helper)
            try json(["mode": mode]).write(to: job)
            // The prepared interpreter records how it was started, then becomes the real one (same PID,
            // so cancellation still reaches the helper).
            let interpreter = folder.appendingPathComponent("python-under-test")
            let wrapper = """
            #!/bin/sh
            printf '%s\\n' "$@" > \(quoted(folder.appendingPathComponent("interpreter-args").path))
            env > \(quoted(folder.appendingPathComponent("interpreter-env").path))
            exec \(quoted(realPython.path)) "$@"
            """
            try Data(wrapper.utf8).write(to: interpreter)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: interpreter.path)
            let prepared = PreparedSoftwareUpdate(jobPath: job.path, helperPath: helper.path,
                pythonPath: interpreter.path, version: "0.2.0",
                backupPath: folder.appendingPathComponent("backup.app").path)
            if mode == "ready" {
                try await installer.launch(prepared, parentPID: pid)
                let deadline = Date().addingTimeInterval(5)
                let observed = folder.appendingPathComponent("observed.json")
                while !FileManager.default.fileExists(atPath: observed.path), Date() < deadline {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                let arguments = try String(contentsOf: folder.appendingPathComponent("interpreter-args"), encoding: .utf8)
                    .split(separator: "\n").map(String.init)
                check(arguments == [helper.path, "install", "--job", job.path, "--parent-pid", String(pid)],
                      "the helper runs on the prepared interpreter, with the script as its first argument")
                let environment = try String(contentsOf: folder.appendingPathComponent("interpreter-env"), encoding: .utf8)
                    .split(separator: "\n").map(String.init)
                check(environment.contains("PYTHONNOUSERSITE=1") && environment.contains("PYTHONDONTWRITEBYTECODE=1")
                      && !environment.contains { $0.hasPrefix("PYTHONHOME=") || $0.hasPrefix("PYTHONPATH=") },
                      "the helper environment is the sanitized runtime environment")
                let data = try Data(contentsOf: observed)
                let commit = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                check(commit["parent_pid"] as? Int == Int(pid) && commit["job_path"] as? String == job.path,
                      "native handoff commits exact job/PID only after helper is ready")
            } else if mode == "fail" {
                do { try await installer.launch(prepared, parentPID: pid); check(false, "reject failed helper") }
                catch { assertions += 1 }
                check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("commit.json").path),
                      "helper failure never commits future replacement")
            } else {
                let task = Task { try await installer.launch(prepared, parentPID: pid) }
                let started = folder.appendingPathComponent("started")
                let deadline = Date().addingTimeInterval(5)
                while !FileManager.default.fileExists(atPath: started.path), Date() < deadline {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                check(FileManager.default.fileExists(atPath: started.path), "cancellation helper started")
                task.cancel()
                do { try await task.value; check(false, "cancelled handoff must fail") }
                catch { assertions += 1 }
                let terminated = folder.appendingPathComponent("terminated")
                let stopDeadline = Date().addingTimeInterval(5)
                while !FileManager.default.fileExists(atPath: terminated.path), Date() < stopDeadline {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                check(FileManager.default.fileExists(atPath: terminated.path), "cancellation stops owned helper")
                check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("commit.json").path),
                      "cancelled handoff leaves no commit")
            }
        }

        // An interpreter that has vanished since `prepare` is refused before anything starts or is committed.
        let vanished = root.appendingPathComponent("handshake-vanished")
        try FileManager.default.createDirectory(at: vanished, withIntermediateDirectories: true)
        let vanishedJob = vanished.appendingPathComponent("job.json")
        try json(["mode": "ready"]).write(to: vanishedJob)
        let orphan = PreparedSoftwareUpdate(jobPath: vanishedJob.path,
            helperPath: vanished.appendingPathComponent("installer.py").path,
            pythonPath: vanished.appendingPathComponent("no-python").path, version: "0.2.0",
            backupPath: vanished.appendingPathComponent("backup.app").path)
        do { try await installer.launch(orphan, parentPID: pid); check(false, "a missing interpreter refuses the handoff") }
        catch { check(error.localizedDescription.contains("Python"), "the refusal names the missing Python runtime") }
        check(!FileManager.default.fileExists(atPath: vanished.appendingPathComponent("commit.json").path)
              && !FileManager.default.fileExists(atPath: vanished.appendingPathComponent("installer.log").path),
              "a missing interpreter leaves no commit and starts no helper")

        // Without a bundled runtime nothing is prepared, and nothing falls back to PATH.
        let lonely = BundledSoftwareUpdateInstaller(helperURL: URL(fileURLWithPath: "/usr/bin/true"), pythonURL: nil)
        do {
            _ = try await lonely.prepare(release: fixtureRelease(), package: vanished.appendingPathComponent("p.dmg"),
                                         target: vanished, cache: vanished)
            check(false, "prepare needs the bundled interpreter")
        } catch { check(error.localizedDescription == PythonRuntime.missingMessage, "prepare reports the missing runtime") }
    }

    /// The install flow hands the App exit to a later default-mode run-loop turn. AppKit's
    /// `.terminateLater` reply is produced by a main-actor task; a terminate started inside a
    /// main-queue callout starves that task in the nested termination loop (2026-11-02 实机卡死).
    @MainActor static func terminationSchedulingChecks() async throws {
        var terminated = 0
        var pending = true
        SoftwareUpdateManager.requestTerminationAfterPendingInstall(
            isPending: { pending }, terminate: { terminated += 1 })
        check(terminated == 0, "exit request is deferred out of the caller's main-queue turn")
        drainMainRunLoop { terminated > 0 }
        check(terminated == 1, "exit request reaches a later default-mode run-loop turn")

        pending = false
        SoftwareUpdateManager.requestTerminationAfterPendingInstall(
            isPending: { pending }, terminate: { terminated += 1 })
        drainMainRunLoop(seconds: 0.2) { false }
        check(terminated == 1, "a cancelled installation never quits the App on the deferred turn")
    }

    /// An exit hand-off that never answers must cancel instead of leaving the spinner forever.
    @MainActor static func exitWatchdogChecks(root: URL) async throws {
        let suite = "local.kaneopilot.update-fixtures.watchdog.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FixtureService(), installer = FixtureInstaller()
        let manager = SoftwareUpdateManager(service: service, installer: installer, defaults: defaults,
            currentVersion: "0.1.0", currentBuild: "2026102101",
            targetURL: root.appendingPathComponent("KaneoPilot.app"),
            cacheURL: root.appendingPathComponent("watchdog"), allowsNetwork: true,
            requestTermination: { }, exitHandshakeTimeout: 0.05)
        await manager.check()
        check(manager.phase == .ready && manager.canInstall, "watchdog fixture reaches install-ready")
        await manager.installAndRestart()
        check(manager.phase == .waitingForExit && manager.hasPendingInstallation,
              "silent exit request leaves the hand-off pending")
        try await Task.sleep(nanoseconds: 300_000_000)
        check(manager.phase == .ready && !manager.hasPendingInstallation
              && (manager.errorMessage ?? "").contains("退出交接超时"),
              "unanswered exit hand-off cancels the installation instead of spinning forever")
    }

    /// Runs the main run loop until `until` is true or the deadline passes.
    @MainActor private static func drainMainRunLoop(seconds: TimeInterval = 2, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// A read-only probe of the production fixed sources. It never starts the manager, a download or an install.
    static func runLiveCheck(channel: SoftwareUpdateChannel, evidenceDirectory: URL) async throws {
        let observations = LiveCheckObservations()
        let transport = GitHubSoftwareUpdateTransport(observer: { observation in
            observations.append(observation)
        })
        let service = GitHubSoftwareUpdateService(transport: transport)
        var evidence: [String: Any] = ["channel": channel.rawValue,
                                       "checked_at": ISO8601DateFormatter().string(from: Date()),
                                       "installed_version": "0.0.0"]
        do {
            let result = try await service.check(SoftwareUpdateCheckRequest(
                channel: channel, installed: try SoftwareVersion("0.0.0")))
            evidence["source"] = result.source.rawValue
            if let candidate = result.candidate {
                evidence["candidate"] = ["tag": candidate.tag, "version": candidate.version,
                                         "source_sha": candidate.sourceSHA, "build_number": candidate.buildNumber]
            } else {
                evidence["candidate"] = NSNull()
            }
            evidence["failure"] = NSNull()
        } catch {
            evidence["source"] = NSNull()
            evidence["candidate"] = NSNull()
            evidence["failure"] = error.localizedDescription
            evidence["failed"] = true
        }
        let collected = observations.values
        evidence["requests"] = collected.map { observation -> [String: Any] in
            var item: [String: Any] = ["host": observation.url.host ?? "", "path": observation.url.path,
                                       "anonymous": true]
            if let status = observation.status { item["status"] = status }
            if let error = observation.error { item["error"] = error }
            return item
        }
        evidence["api_requests"] = collected.filter { $0.url.host == "api.github.com" }.count
        try FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let evidenceURL = evidenceDirectory.appendingPathComponent("live-check.json")
        try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys, .prettyPrinted])
            .write(to: evidenceURL, options: .atomic)
        FileHandle.standardError.write(Data("live-check evidence: \(evidenceURL.path)\n".utf8))
        if evidence["failed"] as? Bool == true {
            throw SoftwareUpdateError.invalid("live check failed: \(evidence["failure"] as? String ?? "unknown")")
        }
    }

    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments.count > 1 {
            if arguments.count == 4, arguments[1] == "--live-check" {
                guard let channel = SoftwareUpdateChannel(rawValue: arguments[2]), arguments[3].hasPrefix("/") else {
                    throw SoftwareUpdateError.invalid("用法：software-update-fixture --live-check <stable|dev> <绝对证据目录>")
                }
                try await runLiveCheck(channel: channel,
                                       evidenceDirectory: URL(fileURLWithPath: arguments[3], isDirectory: true))
                return
            }
            guard arguments.count == 3, arguments[1] == "--live-download", arguments[2].hasPrefix("/") else {
                throw SoftwareUpdateError.invalid("用法：software-update-fixture [--live-download <绝对缓存目录> | --live-check <stable|dev> <绝对证据目录>]")
            }
            let cache = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
            let service = GitHubSoftwareUpdateService()
            guard let selected = try await service.check(SoftwareUpdateCheckRequest(
                channel: .stable, installed: try SoftwareVersion("0.0.0"))).candidate else {
                throw SoftwareUpdateError.invalid("GitHub 正式版检查没有返回候选")
            }
            let progress = LiveDownloadProgress()
            let package = try await service.download(selected, cacheDirectory: cache) { progress.report($0) }
            let evidence: [String: Any] = ["version": selected.version, "tag": selected.tag,
                "source_sha": selected.sourceSHA, "build_number": selected.buildNumber,
                "size": selected.size, "sha256": selected.sha256,
                "package_path": package.path, "download_url": selected.downloadURL.absoluteString,
                "size_verified": true, "sha256_verified": true]
            FileHandle.standardError.write(Data("GitHub Release package size and SHA256 verified.\n".utf8))
            FileHandle.standardOutput.write(try json(evidence))
            FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kp-update-fixtures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try parserChecks()
        try await transportChecks()
        try versionVectorChecks(loadVersionVectors())
        try testReleaseParserChecks()
        try await serviceChecks(root: root)
        try await channelServiceChecks()
        try armPackageChecks()
        try await versionFirstServiceChecks()
        try await managerChecks(root: root)
        try await channelManagerChecks(root: root)
        try await versionFirstManagerChecks(root: root)
        try await cacheAndProgressChecks(root: root)
        try await staticIndexServiceChecks()
        try await staticIndexFailureChecks(root: root)
        try await staticIndexSchedulingChecks(root: root)
        try await staticIndexStateChecks(root: root)
        try await installerHandshakeChecks(root: root)
        try await terminationSchedulingChecks()
        try await exitWatchdogChecks(root: root)
        print("software update fixtures: \(assertions) assertions passed")
    }
}
