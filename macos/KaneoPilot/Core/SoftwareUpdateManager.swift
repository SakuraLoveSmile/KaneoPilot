import Foundation
import AppKit
import Combine

/// Carries the main-actor quit closures into the run-loop block below. The block is created and
/// runs on the main thread only; the unchecked conformance records that this is safe.
private final class DeferredTerminationRequest: @unchecked Sendable {
    let isPending: @MainActor () -> Bool
    let terminate: @MainActor () -> Void

    init(isPending: @escaping @MainActor () -> Bool, terminate: @escaping @MainActor () -> Void) {
        self.isPending = isPending
        self.terminate = terminate
    }
}

struct PreparedSoftwareUpdate: Decodable, Sendable {
    let jobPath: String
    let helperPath: String
    /// The interpreter that runs the helper: a clone of the bundled runtime next to the job, never one inside
    /// the app directory the helper is going to swap away.
    let pythonPath: String
    let version: String
    let backupPath: String

    enum CodingKeys: String, CodingKey {
        case jobPath = "job_path", helperPath = "helper_path", pythonPath = "python_path", version,
             backupPath = "backup_path"
    }
}

protocol SoftwareUpdateInstalling: Sendable {
    func prepare(release: SoftwareRelease, package: URL, target: URL, cache: URL) async throws -> PreparedSoftwareUpdate
    func launch(_ prepared: PreparedSoftwareUpdate, parentPID: Int32) async throws
}

struct BundledSoftwareUpdateInstaller: SoftwareUpdateInstalling {
    let helperURL: URL?
    let pythonURL: URL?

    init(helperURL: URL? = Bundle.main.resourceURL?.appendingPathComponent("core/kanpilot/app_update_installer.py"),
         pythonURL: URL? = PythonRuntime.resolve()) {
        self.helperURL = helperURL
        self.pythonURL = pythonURL
    }

    private static func pythonProcess(_ interpreter: URL) -> Process {
        let process = Process()
        process.executableURL = interpreter
        var environment = PythonRuntime.environment()
        let extra = "\(NSHomeDirectory())/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin"
        environment["PATH"] = environment["PATH"].map { "\(extra):\($0)" } ?? extra
        process.environment = environment
        return process
    }

    func prepare(release: SoftwareRelease, package: URL, target: URL, cache: URL) async throws -> PreparedSoftwareUpdate {
        guard let helperURL, FileManager.default.fileExists(atPath: helperURL.path) else {
            throw SoftwareUpdateError.installation("当前软件缺少更新安装助手，请从发布页下载安装")
        }
        guard let pythonURL else {
            throw SoftwareUpdateError.installation(PythonRuntime.missingMessage)
        }
        guard (try target.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
            throw SoftwareUpdateError.installation("当前 App 是符号链接，请从真实安装目录运行后再更新")
        }
        let payload: [String: Any] = ["package_path": package.standardizedFileURL.resolvingSymlinksInPath().path,
            "target_path": target.standardizedFileURL.resolvingSymlinksInPath().path,
            "cache_path": cache.standardizedFileURL.resolvingSymlinksInPath().path,
            "version": release.version, "build_number": release.buildNumber,
            "source_sha": release.sourceSHA, "sha256": release.sha256, "size": release.size,
            "signature_sha256": release.signatureSHA256]
        let encoded = try JSONSerialization.data(withJSONObject: payload)
        let json = String(decoding: encoded, as: UTF8.self)
        return try await Task.detached(priority: .userInitiated) {
            let process = Self.pythonProcess(pythonURL)
            process.arguments = [helperURL.standardizedFileURL.resolvingSymlinksInPath().path, "prepare", "--json", json]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            // Each helper system-tool call has its own bounded timeout and cleanup.
            // Do not kill preparation between a mount and its guaranteed detach.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard data.count <= SoftwareUpdateSource.metadataLimit else {
                throw SoftwareUpdateError.installation("安装助手返回内容超出限制")
            }
            guard process.terminationStatus == 0 else {
                let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                throw SoftwareUpdateError.installation(message ?? "无法准备更新安装，请重试或从发布页下载安装")
            }
            let prepared = try JSONDecoder().decode(PreparedSoftwareUpdate.self, from: data)
            let jobURL = URL(fileURLWithPath: prepared.jobPath).standardizedFileURL
            let helper = URL(fileURLWithPath: prepared.helperPath).standardizedFileURL
            let python = URL(fileURLWithPath: prepared.pythonPath).standardizedFileURL
            let cacheRoot = cache.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            let appRoot = target.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            guard jobURL.resolvingSymlinksInPath().path.hasPrefix(cacheRoot),
                  helper.deletingLastPathComponent() == jobURL.deletingLastPathComponent(),
                  jobURL.lastPathComponent == "job.json", prepared.version == release.version,
                  FileManager.default.fileExists(atPath: helper.path),
                  FileManager.default.fileExists(atPath: jobURL.path),
                  prepared.pythonPath.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: python.path),
                  !python.resolvingSymlinksInPath().path.hasPrefix(appRoot) else {
                throw SoftwareUpdateError.installation("安装助手返回了无效的安装任务")
            }
            return prepared
        }.value
    }

    func launch(_ prepared: PreparedSoftwareUpdate, parentPID: Int32) async throws {
        let python = URL(fileURLWithPath: prepared.pythonPath)
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw SoftwareUpdateError.installation("更新助手使用的 Python 运行时已不存在，已取消退出，请重新检查更新")
        }
        let process = Self.pythonProcess(python)
        let jobURL = URL(fileURLWithPath: prepared.jobPath)
        let logURL = jobURL.deletingLastPathComponent().appendingPathComponent("installer.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            guard FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw SoftwareUpdateError.installation("无法创建更新安装日志，已取消退出")
            }
        }
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        try log.seekToEnd()
        process.arguments = [prepared.helperPath, "install", "--job", prepared.jobPath,
                             "--parent-pid", String(parentPID)]
        process.currentDirectoryURL = jobURL.deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = log
        process.standardError = log
        // No inherited pipe, shell, or scheduler ownership: the helper survives this App's exit.
        try process.run()
        let resultURL = jobURL.deletingLastPathComponent().appendingPathComponent("result.json")
        let commitURL = jobURL.deletingLastPathComponent().appendingPathComponent("commit.json")
        do {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                try Task.checkCancellation()
                guard process.isRunning else {
                    throw SoftwareUpdateError.installation("更新助手已提前退出；软件尚未替换，请查看安装日志")
                }
                if let data = try? Data(contentsOf: resultURL), data.count <= SoftwareUpdateSource.metadataLimit,
                   let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if result["status"] as? String == "waiting_for_exit" {
                        let commit = try JSONSerialization.data(withJSONObject: ["parent_pid": parentPID, "job_path": prepared.jobPath])
                        try commit.write(to: commitURL, options: .atomic)
                        return
                    }
                    if let error = result["error"] as? String, !error.isEmpty {
                        throw SoftwareUpdateError.installation(error)
                    }
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw SoftwareUpdateError.installation("更新助手未能就绪，已取消退出，请稍后重试")
        } catch {
            try? FileManager.default.removeItem(at: commitURL)
            if process.isRunning { process.terminate() }
            throw error
        }
    }
}

@MainActor
final class SoftwareUpdateManager: ObservableObject {
    static let shared = SoftwareUpdateManager()
    static let checkInterval: TimeInterval = 6 * 60 * 60
    /// A complete check failure retries automatically after this delay instead of waiting the normal period.
    static let failureRetryInterval: TimeInterval = 15 * 60
    /// Two actual checks (manual or automatic) are at least this far apart.
    static let manualCheckInterval: TimeInterval = 60
    /// A persisted wait is clamped to this range so a bad server time cannot lock updates forever.
    static let minimumWait: TimeInterval = 60
    static let maximumWait: TimeInterval = 24 * 60 * 60
    /// How long the install flow waits for the App to actually leave the exit hand-off.
    static let defaultExitHandshakeTimeout: TimeInterval = 120

    /// Requests App exit on a later default-mode run-loop turn.
    ///
    /// AppKit answers a programmatic `terminate` by waiting in a nested run loop for the
    /// delegate's `.terminateLater` reply, and that reply is produced by a `Task { @MainActor }`.
    /// When `terminate` is called from inside a Swift concurrency MainActor job — a GCD
    /// main-queue callout — the nested loop never drains the GCD main queue, so the cleanup
    /// task and its reply never start and the App hangs in `waitingForExit` (2026-11-02 实机
    /// 反馈). Scheduling the request on a default-mode run-loop turn runs it outside that
    /// callout; ordinary Cmd+Q already arrives from a run-loop event callout.
    @MainActor
    static func requestTerminationAfterPendingInstall(
        isPending: @escaping @MainActor () -> Bool = { SoftwareUpdateManager.shared.hasPendingInstallation },
        terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    ) {
        let request = DeferredTerminationRequest(isPending: isPending, terminate: terminate)
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                guard request.isPending() else { return }
                request.terminate()
            }
        }
    }

    enum Phase: Equatable {
        case idle, checking, current, available, downloading, ready, preparing, waitingForExit
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: SoftwareRelease?
    @Published private(set) var downloadedPackage: URL?
    @Published private(set) var progress: Double = 0
    @Published private(set) var errorMessage: String?
    /// Short per-source diagnostics of the last failed check; the UI never shows raw server text.
    @Published private(set) var checkDiagnostics: [String] = []
    /// True only while the current failure came from a check (not from downloading or preparing).
    @Published private(set) var checkFailed = false
    /// Which metadata source answered the last successful check (nil after a failure).
    @Published private(set) var checkSource: SoftwareUpdateSourceKind?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var nextAutomaticCheckAt: Date?
    @Published private(set) var nextManualCheckAt: Date?
    /// Only api.github.com is paused by this time; the static index keeps being checked.
    @Published private(set) var apiNotBefore: Date?
    /// Re-published by the 60-second timer so cooldown texts and the button refresh without a check.
    @Published private(set) var nowTick: Date = Date()
    @Published private(set) var installationResult: String?
    /// Explains why a pending prerelease disappeared when a narrower channel was selected.
    @Published private(set) var channelNotice: String?
    @Published var automaticallyChecks: Bool {
        didSet {
            defaults.set(automaticallyChecks, forKey: Keys.checks)
            if automaticallyChecks { Task { await checkIfDue() } }
        }
    }
    @Published var automaticallyDownloads: Bool {
        didSet {
            defaults.set(automaticallyDownloads, forKey: Keys.downloads)
            if automaticallyDownloads && phase == .available && !isPreview {
                Task { await download() }
            }
        }
    }
    /// The update channel (default: test). A development preview ignores it.
    @Published var channel: SoftwareUpdateChannel {
        didSet {
            guard channel != oldValue else { return }
            defaults.set(channel.rawValue, forKey: Keys.channel)
            channelEpoch += 1
            if channel.followsPrereleases {
                // The last answer may only have covered a narrower channel; look again as soon as possible.
                channelNotice = nil
                markAutomaticDueNow()
                if automaticallyChecks && !isPreview { Task { await check() } }
            } else {
                discardPrereleaseCandidate()
                // A narrowing selection discards any check failure tied to the old candidate, even when
                // there was no prerelease candidate left to clear it inside discardPrereleaseCandidate.
                clearDiscardedCandidateFailure()
            }
        }
    }

    let currentVersion: String
    let currentBuild: String
    let allowsNetwork: Bool
    let targetURL: URL
    let cacheURL: URL
    private let service: any SoftwareUpdateServing
    private let installer: any SoftwareUpdateInstalling
    private let defaults: UserDefaults
    private let requestTermination: @MainActor () -> Void
    private let now: @Sendable () -> Date
    private var lastAttemptAt: Date?
    private var timer: Timer?
    private var started = false
    private var downloadGeneration = 0
    private var downloadTask: Task<URL, Error>?
    /// Bumped whenever the test channel is switched, so answers to older requests can be recognised.
    private var channelEpoch = 0
    private(set) var pendingInstallation: PreparedSoftwareUpdate?
    private let exitHandshakeTimeout: TimeInterval
    private var exitWatchdog: Task<Void, Never>?
    /// A prepared installation that still has to be handed to the helper; read by the
    /// default termination request when its run-loop turn arrives.
    var hasPendingInstallation: Bool { pendingInstallation != nil }

    private enum Keys {
        static let checks = "softwareUpdate.automaticallyChecks"
        static let downloads = "softwareUpdate.automaticallyDownloads"
        static let testBuilds = "softwareUpdate.receivesTestBuilds"
        static let channel = "softwareUpdate.channel"
        static let checked = "softwareUpdate.lastCheckedAt"
        static let attempted = "softwareUpdate.lastAttemptAt"
        static let nextAutomatic = "softwareUpdate.nextAutomaticCheckAt"
        static let nextManual = "softwareUpdate.nextManualCheckAt"
        static let apiNotBefore = "softwareUpdate.apiNotBefore"
        static let release = "softwareUpdate.release"
        static let installJob = "softwareUpdate.installJob"
    }

    init(service: any SoftwareUpdateServing = GitHubSoftwareUpdateService(),
         installer: any SoftwareUpdateInstalling = BundledSoftwareUpdateInstaller(),
         defaults: UserDefaults = .standard,
         currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知",
         currentBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知",
         targetURL: URL = Bundle.main.bundleURL,
         cacheURL: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KaneoPilot/Updates", isDirectory: true),
         allowsNetwork: Bool = Bundle.main.bundleIdentifier == "local.kaneopilot"
            && ProcessInfo.processInfo.environment["KANPILOT_FAKE_STATE"] == nil,
         now: @escaping @Sendable () -> Date = { Date() },
         requestTermination: @escaping @MainActor () -> Void = { SoftwareUpdateManager.requestTerminationAfterPendingInstall() },
         exitHandshakeTimeout: TimeInterval = SoftwareUpdateManager.defaultExitHandshakeTimeout) {
        self.service = service; self.installer = installer; self.defaults = defaults
        self.currentVersion = currentVersion; self.currentBuild = currentBuild
        self.targetURL = targetURL; self.cacheURL = cacheURL; self.allowsNetwork = allowsNetwork
        self.now = now; self.requestTermination = requestTermination
        self.exitHandshakeTimeout = exitHandshakeTimeout
        defaults.register(defaults: [Keys.checks: true, Keys.downloads: true])
        automaticallyChecks = defaults.bool(forKey: Keys.checks)
        automaticallyDownloads = defaults.bool(forKey: Keys.downloads)
        // Records saved before the channel existed kept the test switch; a fresh install starts on the test
        // channel, so a missing record means "test" rather than "stable".
        channel = SoftwareUpdateChannel.stored(defaults.string(forKey: Keys.channel),
                                               legacyTestBuilds: defaults.object(forKey: Keys.testBuilds) as? Bool)
        lastCheckedAt = defaults.object(forKey: Keys.checked) as? Date
        lastAttemptAt = defaults.object(forKey: Keys.attempted) as? Date
        // Persisted waits are re-clamped on every start: an expired value clears, a future one is
        // bounded to 60 s…24 h even if the system clock moved backwards.
        let initMoment = now()
        func restoredGate(_ date: Date?) -> Date? {
            guard let date, date > initMoment else { return nil }
            return min(max(date, initMoment.addingTimeInterval(Self.minimumWait)),
                       initMoment.addingTimeInterval(Self.maximumWait))
        }
        nextManualCheckAt = restoredGate(defaults.object(forKey: Keys.nextManual) as? Date)
        apiNotBefore = restoredGate(defaults.object(forKey: Keys.apiNotBefore) as? Date)
        if let nextManualCheckAt {
            defaults.set(nextManualCheckAt, forKey: Keys.nextManual)
        } else {
            defaults.removeObject(forKey: Keys.nextManual)
        }
        if let apiNotBefore {
            defaults.set(apiNotBefore, forKey: Keys.apiNotBefore)
        } else {
            defaults.removeObject(forKey: Keys.apiNotBefore)
        }
        if let stored = defaults.object(forKey: Keys.nextAutomatic) as? Date {
            nextAutomaticCheckAt = stored
        } else {
            // An older install only knows the last success/attempt: derive the first due time from it.
            // Without either record the first start is due once and stores its own next time afterwards.
            let reference = lastCheckedAt ?? lastAttemptAt
            nextAutomaticCheckAt = reference.map { $0.addingTimeInterval(Self.checkInterval) } ?? now()
        }
        nowTick = now()
    }

    var isPreview: Bool { currentVersion == "0.0.0" }
    /// Whether prereleases of the selected channel take part in checking, downloading and installing.
    var prereleaseChannelActive: Bool { channel.followsPrereleases && !isPreview }
    /// Which kinds a real (non-preview) App may receive from the selected channel.
    var effectiveChannel: SoftwareUpdateChannel { isPreview ? .stable : channel }
    /// The channel picker is locked while a request or the installation hand-off is running.
    var canChangeChannel: Bool {
        allowsNetwork && !isPreview && ![Phase.checking, .preparing, .waitingForExit].contains(phase)
    }
    var installedIsPrerelease: Bool { (try? SoftwareVersion(currentVersion))?.isPrerelease == true }
    var isBusy: Bool { [Phase.checking, .downloading, .preparing, .waitingForExit].contains(phase) }
    /// The check button and every actual check: nothing while busy, and at least 60 s between attempts.
    var canCheck: Bool {
        guard allowsNetwork, !isBusy else { return false }
        guard let allowed = nextManualCheckAt else { return true }
        return now() >= allowed
    }
    /// The time the check button becomes usable again, when a cooldown is active.
    var manualCheckAvailableAt: Date? {
        guard let allowed = nextManualCheckAt, now() < allowed else { return nil }
        return allowed
    }
    var apiResumesAt: Date? {
        guard let allowed = apiNotBefore, now() < allowed else { return nil }
        return allowed
    }
    /// The automatic retry time to show after a failed check; only meaningful while a failure is current.
    var automaticRetryAt: Date? {
        guard checkFailed, let next = nextAutomaticCheckAt, next > now() else { return nil }
        return next
    }
    /// A prerelease candidate is only usable while the selected channel follows it.
    private var candidateAllowed: Bool { release.map { effectiveChannel.allows($0.kind) } ?? false }
    var canDownload: Bool {
        allowsNetwork && !isPreview && release != nil && !isBusy && phase != .ready && candidateAllowed
    }
    var canInstall: Bool {
        allowsNetwork && !isPreview && phase == .ready && downloadedPackage != nil && candidateAllowed
    }

    var statusText: String {
        if !allowsNetwork { return "隔离预览中，软件更新未启动" }
        if phase == .idle, let channelNotice { return channelNotice }
        if phase == .checking { return "正在检查更新…" }
        if checkFailed {
            switch phase {
            case .idle, .current:
                if let lastCheckedAt {
                    return "本次检查失败，上次成功检查：\(lastCheckedAt.formatted(date: .abbreviated, time: .shortened))"
                }
                return "本次检查失败，尚未成功检查过"
            case .available, .ready:
                if let release {
                    let label = release.isPrerelease ? "开发版 " : ""
                    return "上次检查发现的版本：\(label)\(release.version)（本次检查未刷新）"
                }
                return "本次检查失败，上次检查发现的版本未更新"
            default:
                // Downloading/preparing/exiting may follow a failed refresh; the normal phase text wins.
                break
            }
        }
        switch phase {
        case .idle: return isPreview ? "开发预览版，可手动查看正式发布" : "尚未检查更新"
        case .checking: return "正在检查更新…"
        case .current: return "当前已是最新正式版，或当前版本高于已发布版本"
        case .available:
            let version = release?.version ?? ""
            if release?.isPrerelease == true { return "发现开发版 \(version)" }
            return isPreview ? "发现正式版 \(version)；开发预览版请从发布页手动选择" : "发现新版本 \(version)"
        case .downloading: return "正在下载更新 \(Int(progress * 100))%"
        case .ready:
            if let release, release.isPrerelease { return "\(release.version)（开发版）已下载并校验" }
            return "更新已下载并校验，等待安装"
        case .preparing: return "正在校验并准备安装…"
        case .waitingForExit: return "正在保存草稿并安全退出，随后安装并重新启动"
        }
    }

    func start() {
        guard !started, allowsNetwork else { return }
        started = true
        loadInstallationResult()
        Task {
            await restoreCachedRelease()
            await checkIfDue()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                // A restarted App can appear before LaunchServices returns to the helper.
                // Re-read its eventual receipt using the existing timer, independently of network checks.
                self?.nowTick = self?.now() ?? Date()
                self?.loadInstallationResult()
                await self?.checkIfDue()
            }
        }
    }

    func stop() { timer?.invalidate(); timer = nil; started = false; stopExitWatchdog() }

    func checkIfDue() async {
        guard allowsNetwork, automaticallyChecks, !isPreview, !isBusy else { return }
        guard let due = nextAutomaticCheckAt else {
            await performCheck()
            return
        }
        guard now() >= due else { return }
        await performCheck()
    }

    /// A user-initiated check; the shared 60-second gate and the busy state are the only additional limits.
    func check() async {
        guard canCheck else { return }
        await performCheck()
    }

    /// Runs at most one check at a time; both manual and automatic triggers obey the persisted minimum spacing.
    private func performCheck() async {
        guard allowsNetwork, !isBusy else { return }
        let moment = now()
        if let allowed = nextManualCheckAt, moment < allowed { return }
        nowTick = moment
        lastAttemptAt = moment; defaults.set(lastAttemptAt, forKey: Keys.attempted)
        nextManualCheckAt = moment.addingTimeInterval(Self.manualCheckInterval)
        defaults.set(nextManualCheckAt, forKey: Keys.nextManual)
        let prior = phase
        let epoch = channelEpoch
        let activeChannel = effectiveChannel
        phase = .checking; errorMessage = nil; checkDiagnostics = []; checkFailed = false
        checkSource = nil; channelNotice = nil
        do {
            let installed = try SoftwareVersion(currentVersion)
            let result = try await service.check(SoftwareUpdateCheckRequest(
                channel: activeChannel, installed: installed, apiNotBefore: apiNotBefore))
            try Task.checkCancellation()
            guard epoch == channelEpoch else {
                // The channel was switched while this request ran, so its answer no longer applies.
                phase = settledPhase(); markAutomaticDueNow()
                return
            }
            checkSource = result.source
            if result.source == .api { setAPINotBefore(nil) }
            if let candidate = result.candidate {
                try candidate.validate()
                guard activeChannel.allows(candidate.kind) else {
                    throw SoftwareUpdateError.invalid("当前更新通道不会收到该版本的更新")
                }
                let newer = try SoftwareVersion(candidate.version)
                lastCheckedAt = now(); defaults.set(lastCheckedAt, forKey: Keys.checked)
                scheduleSuccess()
                guard SoftwareVersion.isUpdate(installed: installed, installedBuild: currentBuild,
                                               candidate: newer, candidateBuild: candidate.buildNumber) else {
                    settleAsCurrent()
                    return
                }
                let same = release?.hasSameIdentity(as: candidate) ?? false
                release = candidate
                defaults.set(try JSONEncoder().encode(candidate), forKey: Keys.release)
                pruneUpdateCache()
                if same && downloadedPackage != nil {
                    phase = .ready
                } else {
                    downloadedPackage = nil; phase = .available
                    if automaticallyDownloads && !isPreview { await download() }
                }
            } else {
                lastCheckedAt = now(); defaults.set(lastCheckedAt, forKey: Keys.checked)
                scheduleSuccess()
                settleAsCurrent()
            }
        } catch is CancellationError {
            // Cancelling the view or the App is not a network failure: keep the previous state and schedule.
            phase = epoch == channelEpoch ? prior : settledPhase()
        } catch {
            guard epoch == channelEpoch else {
                phase = settledPhase(); markAutomaticDueNow()
                return
            }
            phase = prior
            applyCheckFailure(error)
        }
    }

    private func applyCheckFailure(_ error: Error) {
        checkFailed = true
        checkDiagnostics = []
        if let failure = error as? SoftwareUpdateCheckFailure {
            checkDiagnostics = failure.sourceDiagnostics
            if let api = failure.apiNotBefore, failureInvolvesAPIRateLimit(failure) {
                setAPINotBefore(clamped(api))
            }
            errorMessage = message(for: failure)
        } else {
            errorMessage = "检查更新失败：\(error.localizedDescription)"
        }
        scheduleFailure()
    }

    private func failureInvolvesAPIRateLimit(_ failure: SoftwareUpdateCheckFailure) -> Bool {
        func isRateLimit(_ part: SoftwareUpdateCheckFailure.Part?) -> Bool {
            guard let part, part.source == .api else { return false }
            return part.kind == .rateLimited || part.kind == .secondaryRateLimit
        }
        return isRateLimit(failure.primary) || isRateLimit(failure.fallback)
            || (failure.skippedFallback && failure.apiNotBefore != nil)
    }

    private func message(for failure: SoftwareUpdateCheckFailure) -> String {
        var parts: [SoftwareUpdateCheckFailure.Part] = [failure.primary]
        if let fallback = failure.fallback { parts.append(fallback) }
        func time(_ date: Date?) -> String {
            guard let date else { return "稍后重试" }
            return "预计 \(date.formatted(date: .omitted, time: .shortened)) 后恢复"
        }
        if let limit = parts.first(where: { $0.kind == .rateLimited || $0.kind == .secondaryRateLimit }) {
            let reason = limit.kind == .rateLimited ? "GitHub 请求额度已用完" : "GitHub 请求受到临时限流"
            return "检查更新失败：\(reason)，\(time(limit.notBefore))。上次检查结果尚未刷新。"
        }
        if failure.skippedFallback, let blocked = failure.apiNotBefore {
            return "检查更新失败：\(failure.primary.detail)。兼容接口\(time(blocked))。上次检查结果尚未刷新。"
        }
        if parts.contains(where: { $0.kind == .accessDenied }) {
            return "更新来源拒绝访问（HTTP 403），请检查网络或代理后重试。"
        }
        if let fallback = failure.fallback {
            let label = fallback.source == .api ? "GitHub API" : "更新清单"
            return "检查更新失败：\(failure.primary.detail)；\(label)：\(fallback.detail)。"
        }
        return "检查更新失败：\(failure.primary.detail)。"
    }

    private func markAutomaticDueNow() {
        nextAutomaticCheckAt = now()
        defaults.set(nextAutomaticCheckAt, forKey: Keys.nextAutomatic)
    }

    private func scheduleSuccess() {
        nextAutomaticCheckAt = now().addingTimeInterval(Self.checkInterval)
        defaults.set(nextAutomaticCheckAt, forKey: Keys.nextAutomatic)
    }

    private func scheduleFailure() {
        nextAutomaticCheckAt = now().addingTimeInterval(Self.failureRetryInterval)
        defaults.set(nextAutomaticCheckAt, forKey: Keys.nextAutomatic)
    }

    private func clamped(_ date: Date) -> Date {
        let moment = now()
        return min(max(date, moment.addingTimeInterval(Self.minimumWait)),
                   moment.addingTimeInterval(Self.maximumWait))
    }

    private func setAPINotBefore(_ date: Date?) {
        apiNotBefore = date.map { clamped($0) }
        if let apiNotBefore {
            defaults.set(apiNotBefore, forKey: Keys.apiNotBefore)
        } else {
            defaults.removeObject(forKey: Keys.apiNotBefore)
        }
    }

    func download() async {
        guard canDownload, let selected = release else { return }
        downloadGeneration += 1
        let generation = downloadGeneration
        phase = .downloading
        // The candidate stays, but a failure from the previous refresh must not hide download progress.
        errorMessage = nil; checkFailed = false; checkDiagnostics = []; progress = 0
        // Kept so that closing the test channel can stop a running download of a test build.
        let task: Task<URL, Error> = Task { [service, cacheURL] in
            try await service.download(selected, cacheDirectory: cacheURL) { [weak self] value in
                Task { @MainActor [weak self] in
                    guard self?.phase == .downloading, self?.downloadGeneration == generation else { return }
                    self?.progress = max(0, min(1, value))
                }
            }
        }
        downloadTask = task
        do {
            let package = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            // Closing the test channel ended this download; whatever it produced is not wanted any more.
            guard generation == downloadGeneration else { removeCachedPackage(for: selected); return }
            downloadTask = nil
            downloadedPackage = package; progress = 1; phase = .ready
        } catch {
            guard generation == downloadGeneration else { return }
            downloadTask = nil
            downloadedPackage = nil; phase = .available
            errorMessage = "下载更新失败：\(error.localizedDescription)"
        }
    }

    func installAndRestart() async {
        guard canInstall, let selected = release, let package = downloadedPackage else { return }
        phase = .preparing
        errorMessage = nil; checkFailed = false; checkDiagnostics = []
        do {
            if Bundle.main.bundleIdentifier == "local.kaneopilot",
               NSRunningApplication.runningApplications(withBundleIdentifier: "local.kaneopilot")
                .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
                throw SoftwareUpdateError.installation("还有另一个 KaneoPilot 实例正在运行，请先退出该实例后再安装")
            }
            let prepared = try await installer.prepare(release: selected, package: package, target: targetURL, cache: cacheURL)
            guard release == selected, downloadedPackage == package, candidateAllowed else {
                // The candidate was withdrawn while the helper prepared it, for example by closing the test channel.
                phase = settledPhase()
                return
            }
            pendingInstallation = prepared
            phase = .waitingForExit
            requestTermination()
            startExitWatchdog()
        } catch {
            let reason = error.localizedDescription
            guard release == selected else { phase = settledPhase(); return }
            do {
                try await GitHubSoftwareUpdateService.verifyPackage(at: package, release: selected)
                phase = .ready
                errorMessage = "准备安装失败：\(reason)"
            } catch {
                downloadedPackage = nil; phase = .available
                errorMessage = "更新包已失效，请重新下载：\(reason)"
            }
        }
    }

    /// Called only after drafts and all owned runtime resources have shut down successfully.
    func launchPreparedInstallationAfterShutdown() async -> Bool {
        guard let prepared = pendingInstallation else { return true }
        do {
            try await installer.launch(prepared, parentPID: ProcessInfo.processInfo.processIdentifier)
            guard pendingInstallation?.jobPath == prepared.jobPath else {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: prepared.jobPath)
                    .deletingLastPathComponent().appendingPathComponent("commit.json"))
                return false
            }
            defaults.set(prepared.jobPath, forKey: Keys.installJob)
            pendingInstallation = nil
            stopExitWatchdog()
            return true
        } catch {
            cancelInstallation("无法启动安装助手，已取消更新：\(error.localizedDescription)")
            return false
        }
    }

    func cancelInstallation(_ reason: String) {
        guard pendingInstallation != nil || phase == .waitingForExit else { return }
        stopExitWatchdog()
        if let pendingInstallation {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: pendingInstallation.jobPath)
                .deletingLastPathComponent().appendingPathComponent("commit.json"))
        }
        pendingInstallation = nil
        phase = downloadedPackage == nil ? .available : .ready
        errorMessage = reason
    }

    /// A quit hand-off that never answers must not leave the update section spinning forever.
    /// The watchdog runs on the main actor: once AppKit waits for the `.terminateLater` reply the
    /// main queue keeps draining (the request itself is outside any main-queue callout), so this
    /// task can cancel a hand-off that never produces a reply.
    private func startExitWatchdog() {
        stopExitWatchdog()
        let timeout = exitHandshakeTimeout
        exitWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self,
                  self.phase == .waitingForExit, self.pendingInstallation != nil else { return }
            self.cancelInstallation("退出交接超时，已取消安装。请重试更新；如果仍无法退出，请手动退出后重新打开。")
        }
    }

    private func stopExitWatchdog() {
        exitWatchdog?.cancel()
        exitWatchdog = nil
    }

    /// Brings back the candidate saved by the last check, unless the selected channel no longer follows it.
    func restoreCachedRelease() async {
        // A saved record that cannot be offered any more is dropped quietly with its package: a Universal package
        // of the retired scheme, a record that the installed version has caught up with, or a prerelease while the
        // channel that follows it is off.
        guard !isBusy, let data = defaults.data(forKey: Keys.release),
              let cached = try? JSONDecoder().decode(SoftwareRelease.self, from: data) else { return }
        guard (try? cached.validate()) != nil else {
            discardCachedRelease(cached)
            return
        }
        guard !cached.isPrerelease || effectiveChannel.allows(cached.kind) else {
            // A prerelease saved while its channel was on must not outlive it.
            discardCachedRelease(cached)
            return
        }
        guard let installed = try? SoftwareVersion(currentVersion),
              let candidate = try? SoftwareVersion(cached.version) else { return }
        guard SoftwareVersion.isUpdate(installed: installed, installedBuild: currentBuild,
                                       candidate: candidate, candidateBuild: cached.buildNumber) else {
            discardCachedRelease(cached)
            return
        }
        release = cached; phase = .available
        let package = cached.packageURL(in: cacheURL)
        if FileManager.default.fileExists(atPath: package.path), !isPreview {
            phase = .checking
            do {
                try await GitHubSoftwareUpdateService.verifyPackage(at: package, release: cached)
                guard release == cached else { phase = settledPhase(); return }
                downloadedPackage = package; phase = .ready
            } catch {
                guard release == cached else { phase = settledPhase(); return }
                phase = .available; errorMessage = "已有更新包校验失败，请重新下载"
            }
        }
    }

    /// Narrowing the channel removes everything that exists only for the dropped prerelease: the candidate,
    /// its cached package, a running download of it, the saved record and the install entry. A candidate the
    /// new channel still follows and the installed build are not touched.
    private func discardPrereleaseCandidate() {
        guard let candidate = release, candidate.isPrerelease,
              !effectiveChannel.allows(candidate.kind) else { return }
        let label = "开发版"
        downloadGeneration += 1
        downloadTask?.cancel(); downloadTask = nil
        if pendingInstallation != nil || phase == .waitingForExit {
            cancelInstallation("更新通道已收窄，已取消\(label)安装")
        }
        removeCachedPackage(for: candidate)
        defaults.removeObject(forKey: Keys.release)
        release = nil; downloadedPackage = nil; progress = 0
        clearDiscardedCandidateFailure()
        // A check or hand-off that is still running settles the phase itself when it returns.
        if phase != .checking && phase != .preparing { phase = .idle }
        channelNotice = "更新通道已收窄，已移除待安装的\(label)。"
        // The narrower channel's candidate was not stored, so look for it again at the next due check.
        markAutomaticDueNow()
    }

    /// A failure/diagnostic belongs to the candidate being discarded; clear it with the candidate.
    private func clearDiscardedCandidateFailure() {
        checkFailed = false
        checkDiagnostics = []
        errorMessage = nil
    }

    /// The check found nothing to install: no candidate, no saved record, and no package of an installed or
    /// superseded version.
    private func settleAsCurrent() {
        release = nil; downloadedPackage = nil; phase = .current
        defaults.removeObject(forKey: Keys.release)
        pruneUpdateCache()
    }

    private func discardCachedRelease(_ cached: SoftwareRelease) {
        defaults.removeObject(forKey: Keys.release)
        removeCachedPackage(for: cached)
    }

    /// The phase that matches the stored candidate, for when a request ends without an applicable answer.
    private func settledPhase() -> Phase {
        guard release != nil else { return .idle }
        return downloadedPackage == nil ? .available : .ready
    }

    private func removeCachedPackage(for release: SoftwareRelease) {
        removePackageFolder(release.packageURL(in: cacheURL).deletingLastPathComponent())
    }

    /// Deletes one downloader folder (`<tag>-<sha256>`) that sits directly inside the update cache and is
    /// a real directory; anything else, including install jobs and receipts, is left alone.
    private func removePackageFolder(_ folder: URL) {
        let fm = FileManager.default
        guard folder.deletingLastPathComponent().standardizedFileURL.path == cacheURL.standardizedFileURL.path,
              SoftwareUpdateSource.isPackageFolder(folder.lastPathComponent),
              (try? fm.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType == .typeDirectory else { return }
        try? fm.removeItem(at: folder)
    }

    /// After a successful check, packages that are installed or superseded are not needed any more.
    private func pruneUpdateCache() {
        let keep = release?.packageURL(in: cacheURL).deletingLastPathComponent().lastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cacheURL.path) else { return }
        for name in names where name != keep {
            removePackageFolder(cacheURL.appendingPathComponent(name, isDirectory: true))
        }
    }

    private func loadInstallationResult() {
        guard let path = defaults.string(forKey: Keys.installJob) else { return }
        let job = URL(fileURLWithPath: path).standardizedFileURL
        let root = cacheURL.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard job.resolvingSymlinksInPath().path.hasPrefix(root), job.lastPathComponent == "job.json" else { return }
        let result = job.deletingLastPathComponent().appendingPathComponent("result.json")
        guard let size = try? FileManager.default.attributesOfItem(atPath: result.path)[.size] as? NSNumber,
              size.intValue <= SoftwareUpdateSource.metadataLimit,
              let data = try? Data(contentsOf: result),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let error = object["error"] as? String, !error.isEmpty {
            installationResult = "上次更新未完成：\(error)"
        } else if ["launch_unconfirmed", "recovery_required", "failed", "restored"].contains(object["status"] as? String ?? "") {
            installationResult = "上次更新需要核实，请检查当前版本与安装日志；旧版本备份已保留"
        } else if object["receipt_error"] != nil {
            installationResult = "上次更新的回执保存受阻，请核实当前版本和安装日志"
        } else if object["status"] as? String == "launch_requested" {
            installationResult = "上次更新已替换 App 并请求重新启动；旧版本备份保留在安装目录"
        }
    }
}
