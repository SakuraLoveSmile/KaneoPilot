import SwiftUI
import AppKit
import Combine

@MainActor
final class AppViewModel: ObservableObject {

    // MARK: - 顶层节

    enum Section: String, CaseIterable, Identifiable {
        case dashboard, tasks, sessions, pending, archive, trash, runs, settings
        var id: String { rawValue }
        var title: String {
            switch self {
            case .dashboard: return "总览"
            case .tasks: return "任务"
            case .sessions: return "执行会话"
            case .pending: return "需要你"
            case .archive: return "归档"
            case .trash: return "回收站"
            case .runs: return "运行记录"
            case .settings: return "设置"
            }
        }
        var icon: String {
            switch self {
            case .dashboard: return "square.grid.2x2"
            case .tasks: return "list.bullet.rectangle"
            case .sessions: return "bubble.left"
            case .pending: return "tray.full"
            case .archive: return "archivebox"
            case .trash: return "trash"
            case .runs: return "clock.arrow.circlepath"
            case .settings: return "gearshape"
            }
        }
    }

    // MARK: - 反馈态（ui-spec §6）

    enum Banner: Equatable {
        case offline(String)   // 核心不可达 → 「无法连接调度核心：<原因>」
        case failure(String)   // 读取失败 → 错误横幅
        var message: String {
            switch self {
            case .offline(let reason): return "无法连接调度核心：\(reason)"
            case .failure(let reason): return reason
            }
        }
    }

    // MARK: - 数据

    @Published var tasks: [TaskSummary] = []
    /// 总览与任务页共享筛选；仅改变展示，不改变核心阶段。
    @Published var taskColumnFilter: String?
    /// §5.15.3 归档列表（save_state=archived）。
    @Published var archivedTasks: [TaskSummary] = []
    /// §5.15.3 回收站列表（save_state=trashed）。
    @Published var trashedTasks: [TaskSummary] = []
    /// v2 §4.6：回收站会话段（list-sessions save_state=trashed）。
    @Published var trashedSessions: [SessionInfo] = []
    /// §5.15.5 可关联会话列表（active 任务优先）。
    @Published var sessions: [SessionInfo] = []
    @Published var requests: [RequestItem] = []
    @Published var events: [EventItem] = []
    @Published var overview: Overview?
    @Published var doctor: DoctorResponse?
    @Published var doctorOnline = false
    @Published var doctorRunning = false

    // 仅供隔离验收：与外观、视口覆盖一样，预览启动时直接打开指定任务的详情；正常启动为空。
    @Published var attentionTaskToOpen: String? = ProcessInfo.processInfo.environment["KANPILOT_PREVIEW_OPEN_TASK"]

    // MARK: - 反馈

    enum ReadDomain: Hashable, CaseIterable {
        case overview, tasks, requests, sessions, archive, trashedTasks, trashedSessions, events
    }

    struct EventFilters: Hashable {
        var query = ""
        var stage: String?
        var result: String?
    }

    private struct ReadKey: Hashable {
        let domain: ReadDomain
        let filters: EventFilters?
    }

    private struct ReadFlight {
        let revision: Int
        let task: Task<Void, Never>
    }

    @Published private var loadingDomains: Set<ReadDomain> = []
    @Published private var readErrors: [ReadDomain: Banner] = [:]
    @Published private(set) var showsTrashedSessions = false
    @Published private(set) var eventFilters = EventFilters()
    @Published private(set) var detailRevision = 0
    @Published private(set) var requestRevision = 0
    private var visibleSection: Section?
    private var visibleWindow: UUID?
    private var pageOwner = 0
    private var readRevisions: [ReadDomain: Int] = [:]
    private var readFlights: [ReadKey: ReadFlight] = [:]
    private var eventDebounce: Task<Void, Never>?
    private var eventReloadPending = false
    private var loadedEventFilters: EventFilters?
    private var eventPageVersion = 0
    private var eventsPaged = false
    private var taskWriteRevision = 0
    private var requestWriteRevision = 0
    private var taskDetailReads: [DetailReadKey: Task<(TaskDetail, Result<[EventItem], Error>), Error>] = [:]
    private var requestDetailReads: [DetailReadKey: Task<GetRequestResponse, Error>] = [:]

    private struct DetailReadKey: Hashable {
        let id: String
        let revision: Int
    }

    func isLoading(_ domain: ReadDomain) -> Bool { loadingDomains.contains(domain) }
    var banner: Banner? { visibleDomains.compactMap { readErrors[$0] }.first }
    @Published var toast: String?
    @Published var alertMessage: String?
    @Published var actionInFlight: String?
    @Published var lastRefreshAt: Date?

    // MARK: - 批量整理状态 (T2)
    @Published var batchInProgress: Bool = false
    @Published var batchProgressText: String? = nil
    @Published var batchReport: BatchReport? = nil

    // MARK: - 规划面板（v2 §4.7 / protocol §5.22）

    /// 规划面板 sheet 开关（RootView 呈现）。
    @Published var planningPresented = false
    /// 打开面板时定位的任务（task_id；面板内自动勾选并进入材料准备）。
    @Published var planningFocusTaskID: String?

    // MARK: - 运行记录分页/搜索（v2 §4.3 / protocol §5.21.2）

    /// 下一页游标（list-events before_id）；nil = 没有更多。
    @Published var eventsNextBeforeID: Int? = nil
    /// 「加载更多」在途标记（按钮 spinner + 防重入）。
    @Published var eventsLoadingMore = false
    private var executionAnswerDrafts: [[String]: ExecutionAnswerStore] = [:]
    private var executionStopOperations: [[String]: String] = [:]
    private var planAnswerDrafts: [String: PlanAnswerStore] = [:]
    private var reviewResolutionDrafts: [String: ReviewResolutionStore] = [:]
    private var verificationCheckOperations: [String: VerificationCheckStore] = [:]

    let client = CoreClient()
    /// Engine process and inbox observation belong to the App lifecycle.
    private(set) var executorScheduler: EngineSupervisor?
    @Published var attentionItems: [AttentionItem] = []
    private var attentionSubscription: AnyCancellable?
    /// 手动开发的待处理（KP-DT03，protocol §5.35.5）：和收件箱同一次读取，单独显示、单独计数。
    @Published private(set) var manualTrack: ManualTrack?
    private var manualSubscription: AnyCancellable?
    @Published private(set) var manualScanning = false
    /// 只记扫描命令本身没跑起来的情况；扫描的失败原因存在快照里（`manualTrack.error`）。
    @Published private(set) var manualScanError: String?
    private var pausedSubscription: AnyCancellable?
    @Published private var supervisorPaused: Bool?

    init() {
        executorScheduler = AppRuntime.shared.scheduler
        attentionSubscription = AppRuntime.shared.scheduler.$attentionItems.sink { [weak self] in self?.attentionItems = $0 }
        manualSubscription = AppRuntime.shared.scheduler.$manualTrack.sink { [weak self] track in
            // 引擎后来扫成功了，本页记着的命令失败就不再成立。
            if track?.scannedAt != self?.manualTrack?.scannedAt { self?.manualScanError = nil }
            self?.manualTrack = track
        }
        pausedSubscription = AppRuntime.shared.scheduler.$globalPaused.removeDuplicates().sink { [weak self] in self?.supervisorPaused = $0 }
    }

    @Published var loginItemEnabled = LoginItem.isEnabled
    @Published var loginItemNeedsApproval = LoginItem.needsApproval

    func setLoginItemEnabled(_ on: Bool) {
        do {
            try LoginItem.setEnabled(on)
            loginItemEnabled = LoginItem.isEnabled
            loginItemNeedsApproval = LoginItem.needsApproval
        } catch { alertMessage = error.localizedDescription }
    }

    func runIntakeNow() { AppRuntime.shared.scheduler.checkNow() }

    @discardableResult
    func setProjectAutomation(projectID: String, automation: [String: Any], expectedPolicyRevision: Int?, onSavedCheck: ((String?) -> Void)? = nil) async -> Bool {
        guard actionInFlight == nil else { return false }
        actionInFlight = "保存自动处理设置"
        defer { actionInFlight = nil }
        do {
            var payload: [String: Any] = ["project_id": projectID, "automation": automation]
            if let expectedPolicyRevision { payload["expected_policy_revision"] = expectedPolicyRevision }
            let response = try await client.run("set-project-automation", payload: payload)
            dataDidChange([.overview, .tasks, .requests, .events])
            onSavedCheck?(response["delivery_base_check"] as? String)
            showToast("已保存自动处理设置")
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    func setAutomationGlobal(maxActiveTasks: Int, onError: ((String) -> Void)? = nil) async {
        await perform("保存自动处理并发上限", onError: onError) {
            _ = try await self.client.run("set-automation-global", payload: ["max_active_tasks": maxActiveTasks])
            return "已保存并发上限"
        }
    }

    /// 扫描一次手动开发并重读收件箱（protocol §5.35.3）。引擎每 60 秒也会扫；这里供快照过期、
    /// 「重新扫描」和改完设置后使用。扫描只读各项目，失败时快照保留上一次的内容。
    func scanManualTrack() async {
        guard !manualScanning else { return }
        manualScanning = true
        defer { manualScanning = false }
        do {
            _ = try await client.run("workspace-scan", timeout: 90)
            manualScanError = nil
        } catch {
            manualScanError = error.coreMessage
        }
        await AppRuntime.shared.scheduler.refresh()
    }

    var coreFound: Bool { client.location != nil }
    var coreDescription: String {
        client.location?.displayString ?? "未找到核心（KANPILOT_CORE / Resources/core / ../core）"
    }
    var busy: Bool { actionInFlight != nil }
    var globalPaused: Bool { supervisorPaused ?? overview?.paused?.global ?? false }
    var pauseStatusKnown: Bool { supervisorPaused != nil || overview?.paused?.global != nil }
    var hasData: Bool {
        visibleDomains.contains { domain in
            switch domain {
            case .overview: return overview != nil
            case .tasks: return !tasks.isEmpty
            case .requests: return !requests.isEmpty
            case .sessions: return !sessions.isEmpty
            case .archive: return !archivedTasks.isEmpty
            case .trashedTasks: return !trashedTasks.isEmpty
            case .trashedSessions: return !trashedSessions.isEmpty
            case .events: return !events.isEmpty
            }
        }
    }
    var attentionCount: Int { attentionItems.count }

    private var toastTask: Task<Void, Never>?

    // MARK: - 读取

    private func attempt<T>(_ work: @Sendable () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private func eventsPayload(_ filters: EventFilters, beforeID: Int? = nil) -> [String: Any] {
        var payload: [String: Any] = ["limit": 100]
        if let beforeID { payload["before_id"] = beforeID }
        if !filters.query.isEmpty { payload["query"] = filters.query }
        if let stage = filters.stage { payload["stage"] = stage }
        if let result = filters.result { payload["result"] = result }
        return payload
    }

    private var visibleDomains: [ReadDomain] {
        switch visibleSection {
        case .dashboard, .tasks: return [.overview, .tasks]
        case .pending: return [.overview, .tasks, .requests]
        case .settings: return [.overview]
        case .sessions: return [.sessions]
        case .archive: return [.archive]
        case .trash: return [showsTrashedSessions ? .trashedSessions : .trashedTasks]
        case .runs: return [.events]
        case nil: return []
        }
    }

    func showPage(_ section: Section?, windowID: UUID? = nil) {
        if section == nil && visibleWindow != windowID { return }
        guard section != visibleSection || visibleWindow != windowID else { return }
        let previous = visibleDomains
        visibleSection = section
        visibleWindow = windowID
        if section != .trash { showsTrashedSessions = false }
        changePage(leaving: previous)
    }

    func showTrashedSessions(_ show: Bool) {
        guard visibleSection == .trash, show != showsTrashedSessions else { return }
        let previous = visibleDomains
        showsTrashedSessions = show
        changePage(leaving: previous)
    }

    private func changePage(leaving previous: [ReadDomain]) {
        pageOwner += 1
        for domain in Set(previous).union(loadingDomains) where !visibleDomains.contains(domain) {
            invalidateRead(domain)
        }
        if visibleSection != .runs {
            eventDebounce?.cancel()
            eventReloadPending = false
        }
        scheduleVisibleReads(visibleDomains)
    }

    private func scheduleVisibleReads(_ domains: [ReadDomain]) {
        guard !domains.isEmpty else { return }
        let owner = pageOwner
        Task { await readPage(domains, owner: owner) }
    }

    func refreshPeriodically(windowID: UUID? = nil) async {
        guard !Task.isCancelled, visibleWindow == windowID else { return }
        switch visibleSection {
        case .runs:
            guard eventFilters == EventFilters(), !eventsPaged, !eventsLoadingMore,
                  !eventReloadPending else { return }
        case .dashboard, .tasks, .pending: break
        default: return
        }
        await readPage(visibleDomains, owner: pageOwner)
    }

    func refreshEverythingVisible() async {
        let owner = pageOwner
        guard visibleSection != nil else { return }
        if visibleSection == .runs { cancelEventDebounce() }
        async let status: Void = AppRuntime.shared.scheduler.refresh()
        async let page: Void = refreshVisiblePage(owner: owner)
        _ = await (status, page)
    }

    func refreshCurrentPage() async {
        if visibleSection == .runs { cancelEventDebounce() }
        await refreshVisiblePage(owner: pageOwner)
    }

    private func refreshVisiblePage(owner: Int) async {
        guard owner == pageOwner, visibleSection != nil else { return }
        detailRevision += 1
        requestRevision += 1
        await readPage(visibleDomains, owner: owner)
    }

    private func readPage(_ domains: [ReadDomain], owner: Int) async {
        guard owner == pageOwner else { return }
        await withTaskGroup(of: Void.self) { group in
            for domain in domains {
                group.addTask { await self.readDomain(domain, owner: owner) }
            }
        }
    }

    func readRelatedRequests() async {
        await readDomain(.requests, owner: pageOwner, contextual: true)
    }

    func readPlanningTasks() async {
        await readDomain(.tasks, owner: pageOwner, contextual: true)
    }

    private func invalidateRead(_ domain: ReadDomain) {
        readRevisions[domain, default: 0] += 1
        loadingDomains.remove(domain)
        readErrors[domain] = nil
        if domain == .events { invalidateEventPage() }
    }

    @discardableResult
    func dataDidChange(_ domains: Set<ReadDomain> = [.overview, .tasks, .requests, .events],
                       refresh: Bool = true) -> [ReadDomain] {
        for domain in domains { invalidateRead(domain) }
        if domains.contains(.tasks) { taskWriteRevision += 1; detailRevision += 1 }
        if domains.contains(.requests) { requestWriteRevision += 1; requestRevision += 1 }
        let visible = visibleDomains.filter { domains.contains($0) && !($0 == .events && eventReloadPending) }
        if refresh { scheduleVisibleReads(visible) }
        return visible
    }

    private func readDomain(_ domain: ReadDomain, owner: Int, contextual: Bool = false) async {
        let filters = domain == .events ? eventFilters : nil
        let key = ReadKey(domain: domain, filters: filters)
        while !Task.isCancelled, owner == pageOwner, visibleSection != nil,
              contextual || visibleDomains.contains(domain) {
            if let filters, filters != eventFilters || eventReloadPending { return }
            let revision = readRevisions[domain, default: 0]
            if let flight = readFlights[key] {
                await flight.task.value
                if flight.revision == revision { return }
                continue
            }
            if domain == .events { invalidateEventPage() }
            loadingDomains.insert(domain)
            let task = Task { await applyRead(key, revision: revision, owner: owner) }
            readFlights[key] = ReadFlight(revision: revision, task: task)
            await task.value
            return
        }
    }

    private func applyRead(_ key: ReadKey, revision: Int, owner: Int) async {
        let domain = key.domain
        func ownsResult() -> Bool {
            readRevisions[domain, default: 0] == revision
                && (visibleDomains.contains(domain) || owner == pageOwner)
        }
        defer {
            readFlights[key] = nil
            if ownsResult() { loadingDomains.remove(domain) }
        }
        guard ownsResult() else { return }
        do {
            switch domain {
            case .overview:
                let response = try await client.run("overview", as: Overview.self)
                if ownsResult() { overview = response }
            case .tasks, .archive, .trashedTasks:
                let payload = domain == .tasks ? [:] : ["save_state": domain == .archive ? "archived" : "trashed"]
                let response = try await client.run("list-tasks", payload: payload, as: ListTasksResponse.self)
                if ownsResult() {
                    switch domain {
                    case .tasks: tasks = response.tasks ?? []
                    case .archive: archivedTasks = response.tasks ?? []
                    default: trashedTasks = response.tasks ?? []
                    }
                }
            case .requests:
                let response = try await client.run("list-requests", payload: ["limit": 200], as: ListRequestsResponse.self)
                if ownsResult() { requests = response.requests ?? [] }
            case .sessions, .trashedSessions:
                let payload = domain == .sessions ? [:] : ["save_state": "trashed"]
                let response = try await client.run("list-sessions", payload: payload, as: ListSessionsResponse.self)
                if ownsResult() {
                    if domain == .sessions { sessions = response.sessions ?? [] }
                    else { trashedSessions = response.sessions ?? [] }
                }
            case .events:
                let filters = key.filters ?? EventFilters()
                let response = try await client.run("list-events", payload: eventsPayload(filters), as: ListEventsResponse.self)
                if ownsResult() {
                    events = response.events ?? []
                    eventsNextBeforeID = response.nextBeforeId
                    loadedEventFilters = filters
                    eventsPaged = false
                }
            }
            guard ownsResult(), visibleDomains.contains(domain) else { return }
            readErrors[domain] = nil
            lastRefreshAt = Date()
        } catch {
            guard ownsResult(), visibleDomains.contains(domain) else { return }
            readErrors[domain] = (error as? CoreError)?.isConnectivity == true
                ? .offline(error.coreMessage) : .failure(error.coreMessage)
        }
    }

    /// get-task + list-events(task_id)，供任务详情列与 push 页共用。
    func fetchDetail(taskID: String) async throws -> (TaskDetail, [EventItem]) {
        let (task, events) = try await fetchDetailWithEventResult(taskID: taskID)
        return (task, (try? events.get()) ?? [])
    }

    func fetchDetailWithEventResult(taskID: String) async throws -> (TaskDetail, Result<[EventItem], Error>) {
        let key = DetailReadKey(id: taskID, revision: taskWriteRevision)
        if let current = taskDetailReads[key] { return try await current.value }
        let read = Task {
            defer { taskDetailReads[key] = nil }
            return try await readDetail(taskID: taskID, revision: key.revision)
        }
        taskDetailReads[key] = read
        return try await read.value
    }

    private func readDetail(taskID: String, revision: Int) async throws -> (TaskDetail, Result<[EventItem], Error>) {
        let executionVersions = executionAnswerDrafts.values.filter { $0.taskID == taskID }
            .map { ($0, $0.beginObservation()) }
        async let taskResult = attempt {
            try await self.client.run("get-task", payload: ["task_id": taskID], as: GetTaskResponse.self)
        }
        async let eventsResult = attempt {
            try await self.client.run("list-events", payload: ["task_id": taskID, "limit": 200], as: ListEventsResponse.self)
        }
        let (t, e) = await (taskResult, eventsResult)
        guard revision == taskWriteRevision else { throw CancellationError() }
        guard case .success(let taskResp) = t else {
            if case .failure(let error) = t {
                for (store, version) in executionVersions where store.generation == version { store.loadingFailed(error) }
                throw error
            }
            throw CoreError.badOutput("get-task 无结果")
        }
        for (key, store) in reviewResolutionDrafts where key.hasPrefix("\(taskID)/") {
            store.observe(current: taskResp.task.reviewResolution,
                          canResolve: taskResp.task.allowedActions?.contains("resolve_review_blocker") == true
                            && taskResp.task.readOnly != true)
        }
        for (key, store) in verificationCheckOperations where key.hasPrefix("\(taskID)/") {
            store.observe(executionRunID: taskResp.task.runId, planSHA: taskResp.task.planSha256,
                allowed: false
                    && taskResp.task.readOnly != true)
        }
        for (store, version) in executionVersions where store.generation == version {
            store.observe(current: store.question.isReleaseVerification
                ? taskResp.task.releaseVerificationQuestion : taskResp.task.executionQuestion, currentRunID: taskResp.task.runId,
                          readOnly: taskResp.task.readOnly == true)
        }
        return (taskResp.task, e.map { $0.events ?? [] })
    }

    /// v3 §5.23.1（T1）：get-plan 计划正文核验读取（只读；调用方传当前
    /// 视图快照 plan_sha256 做预期核验，conflict = 计划自发布后已变更）。
    func fetchPlan(taskID: String, expectedPlanSha256: String? = nil) async throws -> GetPlanResponse {
        var payload: [String: Any] = ["task_id": taskID]
        if let expectedPlanSha256, !expectedPlanSha256.isEmpty {
            payload["expected_plan_sha256"] = expectedPlanSha256
        }
        return try await client.run("get-plan", payload: payload,
                                    as: GetPlanResponse.self)
    }

    func runDoctorOnline() async {
        let previous = doctorOnline
        doctorOnline = true
        defer { doctorOnline = previous }
        await runDoctor()
    }

    /// 总览首次出现时的静默离线诊断（KP-UI03 P3）：仅在从未诊断、没有诊断在跑且本次启动还没试过时跑一次；
    /// 不占全局忙碌状态，失败不弹窗，总览摘要停在「尚未诊断」，用户点「在线诊断」重试。
    private var initialDoctorAttempted = false
    func runInitialDoctorIfNeeded() async {
        guard doctor == nil, !doctorRunning, !initialDoctorAttempted else { return }
        initialDoctorAttempted = true
        await runDoctor(quiet: true)
    }

    /// `quiet` 时不置 `actionInFlight`、失败不写 `alertMessage`；默认（含「在线诊断」）行为不变。
    func runDoctor(quiet: Bool = false) async {
        guard !doctorRunning else { return }
        doctorRunning = true
        defer { doctorRunning = false }
        let online = doctorOnline
        if !quiet { actionInFlight = "诊断中" }
        defer { if !quiet { actionInFlight = nil } }
        do {
            doctor = try await client.run("doctor",
                                          payload: ["online": online],
                                          timeout: 120,
                                          as: DoctorResponse.self)
        } catch {
            if !quiet { alertMessage = error.coreMessage }
        }
    }

    // MARK: - 动作

    /// 统一动作入口：执行中禁用 + spinner，成功 toast + 刷新，失败 alert 展示核心 error 原文。
    private func perform(_ label: String,
                         successToast: String? = nil,
                         refreshSaved: Bool = false,
                         affected: Set<ReadDomain> = [.overview, .tasks, .requests, .events],
                         onError: ((String) -> Void)? = nil,
                         _ work: @escaping () async throws -> String?) async {
        guard actionInFlight == nil else { return }
        actionInFlight = label
        defer { actionInFlight = nil }
        do {
            let message = try await work() ?? successToast ?? "已执行：\(label)"
            showToast(message)
            dataDidChange(refreshSaved ? affected.union([.archive, .trashedTasks, .sessions, .trashedSessions]) : affected)
        } catch {
            if let onError { onError(error.coreMessage) }
            else { alertMessage = error.coreMessage }
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // enqueue：kind 由核心按 task.status 推断（protocol §5.3）。
    func enqueue(taskID: String) async {
        await perform("安排下一步") {
            let response = try await self.client.run("enqueue",
                                                     payload: ["task_id": taskID],
                                                     as: EnqueueResponse.self)
            if response.deduplicated == true { return "已有相同请求在队列中" }
            return "已安排下一步"
        }
    }

    func dismissFailedRequests(requestIDs: [String]) async {
        await perform("移除失败记录") {
            _ = try await self.client.run("dismiss-failed-requests",
                                          payload: ["request_ids": requestIDs],
                                          as: OkResponse.self)
            return "已从「需要你」移除，历史保留在运行记录中"
        }
    }

    func resolve(taskID: String, action: String, note: String? = nil, expectedExecutionRunID: String? = nil, expectedPlanSHA256: String? = nil,
                 expectedReviewKey: String? = nil,
                 verificationReportSupplement: Bool = false,
                 requireVerificationOnly: Bool? = nil,
                 onError: ((String) -> Void)? = nil) async {
        let executionRetry = (action == "resume" || action == "retry_verification") && expectedExecutionRunID != nil
        let supplement = action == "retry_verification" && executionRetry && verificationReportSupplement
        await perform(supplement ? "补齐验证报告" : executionRetry ? "重新执行（沿用计划）" : Self.actionLabel(action),
                      successToast: action == "reverify" ? "验证已通过，监控已排队"
                        : supplement ? "补齐验证报告已排队，等待执行端领取"
                        : executionRetry ? "重新执行已排队，等待执行端领取" : nil,
                      onError: onError) {
            var payload: [String: Any] = ["task_id": taskID, "action": action]
            if let note, !note.isEmpty { payload["note"] = note }
            if let expectedExecutionRunID { payload["expected_execution_run_id"] = expectedExecutionRunID }
            if let expectedPlanSHA256 { payload["expected_plan_sha256"] = expectedPlanSHA256 }
            if let expectedReviewKey { payload["expected_review_key"] = expectedReviewKey }
            if let requireVerificationOnly { payload["verification_report_supplement"] = requireVerificationOnly }
            _ = try await self.client.run("resolve", payload: payload, as: OkResponse.self)
            return nil
        }
    }

    func continueExecution(taskID: String, runID: String, candidate: ExecutionContinuationCandidate,
                           onError: ((String) -> Void)? = nil) async -> ExecutionContinuationResponse? {
        var outcome: ExecutionContinuationResponse?
        await perform("核对成果并继续", onError: onError) {
            let response = try await self.client.run("continue-execution",
                payload: candidate.payload(taskID: taskID, runID: runID), timeout: 120,
                as: ExecutionContinuationResponse.self)
            guard response.taskId == taskID, response.runId == runID,
                  ["queued", "starting", "verification_required", "blocked"].contains(response.status) else {
                throw CoreError.badOutput("续接结果与当前任务或轮次不匹配，请刷新后重新核验。")
            }
            if response.status == "blocked" {
                throw CoreError.badOutput(response.detail)
            }
            outcome = response
            return response.detail
        }
        return outcome
    }

    /// kp-cont01：向同一 Plus 会话发送继续当前 Goal 的指令（确认由界面二次确认）。
    func requestContinuation(taskID: String, runID: String,
                             onError: ((String) -> Void)? = nil) async -> RequestContinuationResponse? {
        var outcome: RequestContinuationResponse?
        await perform("继续执行", onError: onError) {
            let response = try await self.client.run(
                "request-continuation",
                payload: ["task_id": taskID, "run_id": runID, "confirm": true,
                          "operation_id": UUID().uuidString],
                timeout: 120, as: RequestContinuationResponse.self)
            guard ["continued", "sent"].contains(response.status) else {
                throw CoreError.badOutput("继续执行结果与当前任务不匹配，请刷新后重试")
            }
            outcome = response
            return "已继续执行，正在接管观察"
        }
        return outcome
    }

    /// kp-cont01：核对未确认的继续发送。`confirm=false` 只读，不做任何写入。
    func reconcileContinuation(taskID: String, runID: String, confirm: Bool,
                               onError: ((String) -> Void)? = nil,
                               onResult: ((ReconcileContinuationResponse) -> Void)? = nil) async {
        await perform(confirm ? "回收发送槽" : "核对发送结果",
                      onError: onError) {
            let response = try await self.client.run(
                "reconcile-continuation",
                payload: ["task_id": taskID, "run_id": runID,
                          "dry_run": !confirm, "confirm": confirm],
                timeout: 120, as: ReconcileContinuationResponse.self)
            onResult?(response)
            if !confirm { return response.detail ?? "已核对发送结果" }
            switch response.status {
            case "released": return "已回收发送槽，可再次继续执行"
            case "continued": return "已找到本轮次，正在接管观察"
            default: return "发送结果仍无法确认，请在会话页核对"
            }
        }
    }

    func currentEngineFixRevert(taskID: String) async throws -> EngineFixRevert {
        let task = try await client.run("get-task", payload: ["task_id": taskID], as: GetTaskResponse.self).task
        guard task.allowedActions?.contains("revert_engine_fix") == true, let candidate = task.engineFixRevert else {
            throw CoreError.exited(status: 1, message: "自动补救撤回候选已变化，请刷新后重试。", code: "conflict")
        }
        return candidate
    }

    func revertEngineFix(taskID: String, candidate: EngineFixRevert) async {
        do {
            guard try await currentEngineFixRevert(taskID: taskID) == candidate else {
                throw CoreError.exited(status: 1, message: "自动补救撤回候选已变化，请刷新后重试。", code: "conflict")
            }
            await resolve(taskID: taskID, action: "revert_engine_fix",
                          expectedExecutionRunID: candidate.executionRunId, expectedPlanSHA256: candidate.planSha256)
        } catch {
            alertMessage = error.coreMessage
            await refreshCurrentPage()
        }
    }

    func currentReviewRepair(taskID: String) async throws -> ReviewRepair {
        let task = try await client.run("get-task", payload: ["task_id": taskID], as: GetTaskResponse.self).task
        guard task.readOnly != true, let repair = task.reviewRepair, repair.canStart else {
            throw CoreError.exited(status: 1, message: "修复候选已变化或当前不可启动，请刷新后检查。", code: "conflict")
        }
        return repair
    }

    /// 只读预检，不调用模型；候选指纹须原样交给用户确认后的 start。
    func prepareTaskAIAction(taskID: String, kind: String = "merge_conflict") async throws -> TaskAIActionCandidate {
        guard actionInFlight == nil else {
            throw CoreError.exited(status: 1, message: "有操作正在进行，请稍后重试。", code: "conflict")
        }
        actionInFlight = kind == "build_failure" ? "正在核对构建…" : "正在核对 PR…"
        defer { actionInFlight = nil }
        let response = try await client.run("prepare-task-ai-action", payload: [
            "task_id": taskID, "kind": kind
        ], timeout: 120, as: PrepareTaskAIActionResponse.self)
        guard response.candidate.taskId == taskID, response.candidate.kind == kind else {
            throw CoreError.exited(status: 1, message: "AI 处理候选身份不匹配，请重新核对。", code: "conflict")
        }
        return response.candidate
    }

    func startTaskAIAction(candidate: TaskAIActionCandidate, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，AI 处理尚未启动，请稍后重新核对。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("开始 AI 处理", onError: onError) {
            let response = try await self.client.run("start-task-ai-action", payload: [
                "task_id": candidate.taskId, "kind": candidate.kind,
                "expected_context_sha256": candidate.contextSha256,
                "expected_config_sha256": candidate.configSha256, "confirm": true
            ], timeout: 120, as: StartTaskAIActionResponse.self)
            guard response.ok else {
                throw CoreError.exited(status: 1, message: "AI 处理未确认启动，请刷新查看处理记录。", code: "conflict")
            }
            return response.alreadyStarted == true ? "已有相同 AI 处理，请查看处理状态" : "AI 处理已排队，等待执行端领取"
        }
    }

    func prepareTaskRelease(taskID: String) async throws -> PrepareTaskReleaseResponse {
        guard actionInFlight == nil else {
            throw CoreError.exited(status: 1, message: "有操作正在进行，请稍后再准备发布。", code: "conflict")
        }
        actionInFlight = "准备构建发布"
        defer { actionInFlight = nil }
        let candidate = try await client.run("prepare-task-release", payload: ["task_id": taskID],
                                            timeout: 300, as: PrepareTaskReleaseResponse.self)
        guard candidate.taskId == taskID, candidate.release.canStart,
              candidate.release.state != "unknown", candidate.contextSha256?.isEmpty == false else {
            throw CoreError.exited(status: 1, message: candidate.release.reason, code: "conflict")
        }
        return candidate
    }

    // BEGIN EXTERNAL BUILD REPAIR METHODS
    func prepareExternalBuildRepair(taskID: String, prNumber: Int) async throws -> PrepareExternalBuildRepairResponse {
        guard actionInFlight == nil else { throw CoreError.exited(status: 1, message: "有操作正在进行，请稍后重试。", code: "conflict") }
        actionInFlight = "核对已合并修复"
        defer { actionInFlight = nil }
        let result = try await client.run("prepare-external-build-repair", payload: ["task_id": taskID, "pr_number": prNumber], timeout: 300, as: PrepareExternalBuildRepairResponse.self)
        guard result.taskId == taskID, result.candidate.taskId == taskID, result.candidate.prNumber == prNumber,
              !result.contextSha256.isEmpty, result.contextSha256 == result.candidate.contextSha256 else {
            throw CoreError.exited(status: 1, message: "修复候选身份不匹配，请重新核对。", code: "conflict")
        }
        return result
    }

    func acceptExternalBuildRepair(candidate: PrepareExternalBuildRepairResponse, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，修复尚未关联。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("关联已合并修复", onError: onError) {
            let result = try await self.client.run("accept-external-build-repair", payload: ["task_id": candidate.taskId,
                "pr_number": candidate.candidate.prNumber, "expected_context_sha256": candidate.contextSha256, "confirm": true], timeout: 300, as: AcceptExternalBuildRepairResponse.self)
            guard result.ok else { throw CoreError.exited(status: 1, message: "修复尚未确认关联，请刷新检查。", code: "conflict") }
            return "已关联修复；验证与新批次尚未启动"
        }
    }

    func prepareReleaseVerification(taskID: String, restarting: Bool = false) async throws -> PrepareReleaseVerificationResponse {
        guard actionInFlight == nil else { throw CoreError.exited(status: 1, message: "有操作正在进行，请稍后重试。", code: "conflict") }
        actionInFlight = "准备完整验证"
        defer { actionInFlight = nil }
        let result = try await client.run(restarting ? "prepare-restart-release-verification" : "prepare-release-verification", payload: ["task_id": taskID], timeout: 300, as: PrepareReleaseVerificationResponse.self)
        guard result.taskId == taskID, !result.contextSha256.isEmpty,
              result.verification.contextSha256 == result.contextSha256,
              result.verification.state == "prepared", result.verification.targetSha?.isEmpty == false,
              result.verification.commands?.isEmpty == false, result.verification.modelSummary?.label.isEmpty == false else {
            throw CoreError.exited(status: 1, message: result.verification.reason ?? "验证候选不完整，请重新准备。", code: "conflict")
        }
        guard !restarting || (result.expectedVerificationId?.isEmpty == false && result.expectedContextSha256?.isEmpty == false && result.expectedReportSha256?.isEmpty == false) else {
            throw CoreError.exited(status: 1, message: "原验证及报告身份不完整，请重新核对。", code: "conflict")
        }
        guard restarting == result.isRestart else {
            throw CoreError.exited(status: 1, message: "验证操作身份不匹配，请重新核对。", code: "conflict")
        }
        return result
    }

    func startReleaseVerification(candidate: PrepareReleaseVerificationResponse, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，验证尚未启动。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("开始完整验证", onError: onError) {
            var payload: [String: Any] = ["task_id": candidate.taskId, "expected_context_sha256": candidate.contextSha256]
            if candidate.isRestart {
                guard let verificationID = candidate.expectedVerificationId, let context = candidate.expectedContextSha256,
                      let report = candidate.expectedReportSha256 else {
                    throw CoreError.exited(status: 1, message: "原验证及报告身份不完整，请重新准备。", code: "conflict")
                }
                payload["expected_verification_id"] = verificationID
                payload["expected_context_sha256"] = context
                payload["expected_report_sha256"] = report
            }
            let result = try await self.client.run(candidate.isRestart ? "restart-release-verification" : "start-release-verification",
                payload: payload, timeout: 300, as: ReleaseVerificationMutationResponse.self)
            return result.verification.reason ?? (candidate.verification.modelSummary?.permissionMode == "auto"
                ? "独立验证已安排，将自动继续验证" : "独立验证已安排，可核对验证结果")
        }
    }

    func syncReleaseVerification(taskID: String, verificationID: String, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，尚未核对验证结果。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("核对验证结果", onError: onError) {
            let result = try await self.client.run("sync-release-verification", payload: ["task_id": taskID,
                "verification_id": verificationID], timeout: 300, as: ReleaseVerificationMutationResponse.self)
            return result.verification.reason ?? result.verification.stateLabel
        }
    }
    // END EXTERNAL BUILD REPAIR METHODS

    func startTaskRelease(candidate: PrepareTaskReleaseResponse, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，发布尚未开始，请稍后重新准备。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        guard let context = candidate.contextSha256, !context.isEmpty,
              candidate.release.canStart, candidate.release.state != "unknown" else {
            if let onError { onError(candidate.release.reason) } else { alertMessage = candidate.release.reason }
            return
        }
        await perform("构建并发布", onError: onError) {
            let response = try await self.client.run("start-task-release", payload: [
                "task_id": candidate.taskId, "expected_context_sha256": context
            ], timeout: 300, as: TaskReleaseMutationResponse.self)
            return response.release.reason
        }
    }

    func abandonUnsentRelease(batchID: String, contextSHA256: String, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，尚未放弃批次，请稍后重试。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("放弃未发送批次", onError: onError) {
            let response = try await self.client.run("abandon-unsent-release", payload: [
                "batch_id": batchID, "expected_context_sha256": contextSHA256
            ], timeout: 300, as: TaskReleaseMutationResponse.self)
            return response.release.reason
        }
    }

    func syncReleaseBatch(batchID: String, onError: ((String) -> Void)? = nil) async {
        guard actionInFlight == nil else {
            let message = "有操作正在进行，尚未同步发布结果，请稍后重试。"
            if let onError { onError(message) } else { alertMessage = message }
            return
        }
        await perform("同步发布结果", onError: onError) {
            let response = try await self.client.run("sync-release-batch", payload: ["batch_id": batchID],
                                                    timeout: 300, as: TaskReleaseMutationResponse.self)
            return response.release.reason
        }
    }

    func closeoutParentTask(taskID: String, contextSHA256: String) async {
        await perform("收尾校验") {
            let response = try await self.client.run("closeout-parent-task", payload: [
                "task_id": taskID, "expected_context_sha256": contextSHA256
            ], timeout: 300, as: CloseoutParentTaskResponse.self)
            switch response.outcome {
            case "completed": return "收尾校验通过，任务已完成"
            case "unknown": return "完成同步待确认；可再次只读核对结果"
            default: return response.parentCloseout.reason
            }
        }
    }

    /// KP-MG06：补验证卡在「发送未知 / provider 已移除」时的两条恢复动作。
    func rebindReleaseVerification(taskID: String, onError: ((String) -> Void)? = nil) async {
        await perform("重绑验证", successToast: "已重绑到当前执行配置，可重新准备验证", onError: onError) {
            _ = try await self.client.run("rebind-release-verification",
                                          payload: ["task_id": taskID, "confirm": true],
                                          timeout: 120, as: OkResponse.self)
            return nil
        }
    }

    func resetReleaseVerification(taskID: String, verificationID: String, contextSHA256: String,
                                  onError: ((String) -> Void)? = nil) async {
        await perform("重置验证", successToast: "已重置这次补验证，可重新准备", onError: onError) {
            _ = try await self.client.run("reset-release-verification", payload: [
                "task_id": taskID, "verification_id": verificationID,
                "expected_context_sha256": contextSHA256, "confirm": true
            ], timeout: 120, as: OkResponse.self)
            return nil
        }
    }

    /// KP-MG06：二级任务的人工确认收口。核心只读核对已评审内容是否已在目标
    /// 分支，通过后才把任务置为完成；这里只负责传身份与展示结果。
    func confirmFollowupCloseout(taskID: String, prNumber: Int? = nil, note: String? = nil) async {
        await perform("确认收口", successToast: "已确认收口，任务转为完成") {
            // 不传交付头：收尾提交会让分支头前进，身份以核心读取的工作树 HEAD 为准，
            // 交付头只在任务详情里展示（KP-MG06）。
            var payload: [String: Any] = ["task_id": taskID, "confirm": true]
            if let prNumber { payload["pr_number"] = prNumber }
            if let note, !note.isEmpty { payload["note"] = note }
            let response = try await self.client.run("confirm-followup-closeout",
                                                     payload: payload, timeout: 300,
                                                     as: FollowupCloseoutResponse.self)
            guard response.taskId == taskID, response.status == "done" else {
                throw CoreError.badOutput("收口结果与当前任务不一致，请刷新后重新核对。")
            }
            return nil
        }
    }

    func startReviewRepair(taskID: String, candidate: ReviewRepair) async {
        await perform("开始修复会话", successToast: "修复会话已排队，等待执行端领取") {
            guard try await self.currentReviewRepair(taskID: taskID) == candidate else {
                throw CoreError.exited(status: 1, message: "评审报告或修复身份已变化，请重新确认。", code: "conflict")
            }
            var payload = candidate.startFields
            payload["task_id"] = taskID
            _ = try await self.client.run("start-review-repair", payload: payload, as: OkResponse.self)
            return nil
        }
    }

    func recoverReview(taskID: String, recovery: ReviewRecovery) async {
        await perform("恢复评审阶段", successToast: "已恢复到待评审；评审尚未开始") {
            _ = try await self.client.run("resolve", payload: [
                "task_id": taskID, "action": "recover_review",
                "expected_execution_run_id": recovery.executionRunId,
                "expected_failed_review_request_id": recovery.failedReviewRequestId,
            ], as: OkResponse.self)
            return nil
        }
    }

    func pendingVerificationCheckStore(taskID: String) -> VerificationCheckStore? {
        verificationCheckOperations.first(where: {
            $0.key.hasPrefix("\(taskID)/") && $0.value.hasPendingOperation
        })?.value
    }

    func verificationCheckStore(taskID: String, executionRunID: String, planSHA: String,
                                restored: VerificationCheckOperation? = nil) -> VerificationCheckStore {
        if let pending = pendingVerificationCheckStore(taskID: taskID) { return pending }
        let key = "\(taskID)/\(executionRunID)/\(planSHA)"
        if let store = verificationCheckOperations[key] { return store }
        let store = VerificationCheckStore(executionRunID: executionRunID, planSHA: planSHA, restored: restored,
            run: { _ in
                throw CoreError.badOutput("Pilot 不再运行本机验证；请让 Plus 重新执行并验证，或重新核验已有证据。")
            }, status: { [weak self] operationID in
                guard let self else { throw CoreError.coreMissing }
                return try await self.client.run("get-verification-check-status", payload: [
                    "task_id": taskID, "operation_id": operationID,
                ], as: VerificationCheckStatusResponse.self)
            }, didFinish: { [weak self] passed in
                guard let self else { return }
                self.showToast(passed ? "验证检查已通过，继续推进" : "验证检查未通过，请查看具体结果")
                self.dataDidChange()
            })
        verificationCheckOperations[key] = store
        return store
    }

    func pendingReviewResolutionStore(taskID: String) -> ReviewResolutionStore? {
        reviewResolutionDrafts.first(where: {
            $0.key.hasPrefix("\(taskID)/") && $0.value.hasPendingOperation
        })?.value
    }

    func expiredReviewResolutionStore(taskID: String) -> ReviewResolutionStore? {
        reviewResolutionDrafts.first(where: {
            $0.key.hasPrefix("\(taskID)/") && $0.value.isStale && $0.value.snapshot.hasContent
                && !$0.value.prepared && !$0.value.submitted
        })?.value
    }

    func discardStaleReviewEvidence(taskID: String, store: ReviewResolutionStore) async throws {
        guard store.isStale && !store.awaitingReceipt && !store.awaitingPreparationReceipt
                && !store.submitting && !store.preparing else { return }
        _ = try await fetchDetail(taskID: taskID)
        reviewResolutionDrafts = reviewResolutionDrafts.filter { $0.value !== store }
        objectWillChange.send()
        detailRevision += 1
    }

    func reviewResolutionStore(taskID: String, resolution: ReviewResolution) -> ReviewResolutionStore {
        if let pending = pendingReviewResolutionStore(taskID: taskID) { return pending }
        if let stale = expiredReviewResolutionStore(taskID: taskID) { return stale }
        let key = "\(taskID)/\(resolution.id)"
        if let store = reviewResolutionDrafts[key] { return store }
        let store = ReviewResolutionStore(resolution: resolution, prepare: { [weak self] in
            guard let self else { throw CoreError.coreMissing }
            guard !self.busy else { throw ReviewResolutionError.operationBusy }
            self.actionInFlight = "准备评审修复"
            defer { self.actionInFlight = nil }
            let response = try await self.client.run("prepare-review-repair",
                payload: resolution.payload(taskID: taskID), as: PrepareReviewRepairResponse.self)
            guard response.ok, response.taskId == taskID else { throw CoreError.badOutput("修复规划未确认成功") }
        }, submit: { [weak self] snapshot, operationID in
            guard let self else { throw CoreError.coreMissing }
            guard !self.busy else { throw ReviewResolutionError.operationBusy }
            self.actionInFlight = "补充评审证据"
            defer { self.actionInFlight = nil }
            var payload = resolution.payload(taskID: taskID)
            payload["evidence_text"] = snapshot.text
            payload["local_paths"] = snapshot.localPaths
            payload["operation_id"] = operationID
            let response = try await self.client.run("supplement-review", payload: payload,
                                                    as: SupplementReviewResponse.self)
            guard response.ok, !response.requestId.isEmpty else { throw CoreError.badOutput("新评审未确认排队成功") }
            return response
        }, didSubmit: { [weak self] in
            guard let self else { return }
            self.showToast("补充证据已保存，新一轮评审已排队")
            self.dataDidChange()
        }, didPrepare: { [weak self] in
            guard let self else { return }
            self.showToast("已准备修复规划，请核对材料后继续")
        }, refresh: { [weak self] in
            guard let self else { return }
            _ = try? await self.fetchDetail(taskID: taskID)
            self.detailRevision += 1
        })
        reviewResolutionDrafts[key] = store
        return store
    }

    func recheck(taskID: String, onResult: @escaping (RecheckResponse) -> Void) async {
        await perform("重新校验") {
            let result = try await self.client.run("recheck",
                                                   payload: ["task_id": taskID],
                                                   timeout: 120,
                                                   as: RecheckResponse.self)
            guard result.taskId == nil || result.taskId == taskID else {
                throw CoreError.badOutput("校验结果与当前任务不匹配，请重新校验。")
            }
            onResult(result)
            return result.conclusion.rawValue
        }
    }

    func rerunChecks(taskID: String) async {
        await perform("重跑失败检查") {
            _ = try await self.client.run("rerun-checks", payload: ["task_id": taskID],
                                           as: OkResponse.self)
            return "已请求重跑失败的检查，稍后自动核对结果"
        }
    }

    func setPriority(requestID: String?, taskID: String, priority: Int) async {
        await perform("调整顺序") {
            var payload: [String: Any] = ["task_id": taskID, "priority": priority]
            if let requestID { payload["request_id"] = requestID }
            _ = try await self.client.run("set-priority", payload: payload, as: OkResponse.self)
            return "已调整顺序"
        }
    }

    func setPaused(stage: String?, paused: Bool) async {
        let label = paused ? "暂停自动推进" : "恢复自动推进"
        await perform(label, affected: [.overview, .events]) {
            let response = try await self.client.run("set-paused",
                                          payload: ["stage": stage ?? NSNull(), "paused": paused],
                                          as: SetPausedResponse.self)
            self.executorScheduler?.recordPauseReceipt(response.paused?.global)
            return paused ? "已暂停自动推进" : "已恢复自动推进"
        }
    }

    func toggleGlobalPause() async {
        await setPaused(stage: nil, paused: !globalPaused)
    }

    // MARK: - §5.15.2 归档 / 回收站 / 恢复

    /// 归档：移出活跃看板，保留全部详情与会话，可恢复。
    func archiveTask(taskID: String) async {
        await perform("归档", successToast: "已归档", refreshSaved: true) {
            let response = try await self.client.run("archive-task",
                                                     payload: ["task_id": taskID],
                                                     as: OkResponse.self)
            return response.deduplicated == true ? "任务已处于归档状态" : "已归档"
        }
    }

    /// 移入本地回收站（不影响 Kaneo，可恢复；不提供永久删除）。
    func trashTask(taskID: String) async {
        await perform("移入回收站", successToast: "已移入本地回收站", refreshSaved: true) {
            let response = try await self.client.run("trash-task",
                                                     payload: ["task_id": taskID],
                                                     as: OkResponse.self)
            return response.deduplicated == true ? "任务已在回收站中" : "已移入本地回收站"
        }
    }

    /// §4.5 恢复：默认暂停自动推进；勾选时 resume_auto=true。
    func restoreTask(taskID: String, resumeAuto: Bool) async {
        await perform("恢复", successToast: resumeAuto ? "已恢复并恢复自动推进" : "已恢复（自动推进已暂停）",
                      refreshSaved: true) {
            _ = try await self.client.run("restore-task",
                                          payload: ["task_id": taskID,
                                                    "resume_auto": resumeAuto],
                                          as: OkResponse.self)
            return nil
        }
    }

    /// §5.15.6 resume-auto：恢复自动推进（auto_advance_paused=1 时）。
    /// 协议未给独立命令，按 §5.15.2「restore-task 对 active 任务幂等」实现：
    /// restore-task {resume_auto: true} 置 auto_advance_paused=0。
    func resumeAuto(taskID: String) async {
        await perform("恢复自动推进", successToast: "已恢复自动推进", refreshSaved: true) {
            _ = try await self.client.run("restore-task",
                                          payload: ["task_id": taskID,
                                                    "resume_auto": true],
                                          as: OkResponse.self)
            return nil
        }
    }

    // MARK: - v2 §5.20 永久从列表移除（purge-task / purge-session）

    /// purge-task {task_id, expected_save_state:"trashed"}；冲突错误原文上抛 alert。
    func purgeTask(taskID: String) async {
        await perform("永久从列表移除", refreshSaved: true) {
            let response = try await self.client.run(
                "purge-task",
                payload: ["task_id": taskID, "expected_save_state": "trashed"],
                as: OkResponse.self)
            return response.deduplicated == true
                ? "任务已不在列表中" : "已永久从列表移除"
        }
    }

    /// purge-session {task_id, run_id, expected_save_state:"trashed"}。
    func purgeSession(taskID: String, runID: String) async {
        await perform("永久从列表移除", refreshSaved: true) {
            let response = try await self.client.run(
                "purge-session",
                payload: ["task_id": taskID, "run_id": runID,
                          "expected_save_state": "trashed"],
                as: OkResponse.self)
            return response.deduplicated == true
                ? "会话已不在列表中" : "已永久从列表移除"
        }
    }

    func forcePurgeSession(taskID: String, runID: String, saveState: String) async {
        await perform("强制删除残留会话", refreshSaved: true) {
            let response = try await self.client.run(
                "force-purge-session",
                payload: ["task_id": taskID, "run_id": runID,
                          "expected_save_state": saveState], as: OkResponse.self)
            return response.deduplicated == true ? "会话已不在列表中" : "已删除残留会话"
        }
    }

    func cancelPlan(requestID: String, taskID: String) async {
        await perform("终止排队计划") {
            _ = try await self.client.run(
                "cancel-request", payload: ["request_id": requestID, "task_id": taskID],
                as: OkResponse.self)
            return "已终止排队计划"
        }
    }

    /// §5.16.2 会话回收站（列表行菜单用）：trash-session。
    func trashSession(taskID: String, runID: String) async {
        await perform("移入回收站", successToast: "已移入会话回收站",
                      refreshSaved: true) {
            _ = try await self.client.run(
                "trash-session",
                payload: ["task_id": taskID, "run_id": runID,
                          "expected_save_state": "active"],
                as: OkResponse.self)
            return nil
        }
    }

    /// §5.16.2 restore-session（无禁止条件，幂等）。
    func restoreSession(taskID: String, runID: String) async {
        await perform("恢复", successToast: "已恢复会话", refreshSaved: true) {
            _ = try await self.client.run(
                "restore-session",
                payload: ["task_id": taskID, "run_id": runID],
                as: OkResponse.self)
            return nil
        }
    }

    /// v2 §4.6 可选「清空当前分类」：对确认时快照的对象逐项 purge，
    /// 逐项失败单独报告（不中断其余）；结束后汇总失败原因。
    func purgeAllTrashedTasks(snapshot: [TaskSummary]) async {
        guard !snapshot.isEmpty, actionInFlight == nil else { return }
        actionInFlight = "永久从列表移除"
        defer { actionInFlight = nil }
        var failed: [String] = []
        for task in snapshot {
            do {
                _ = try await client.run(
                    "purge-task",
                    payload: ["task_id": task.taskId,
                              "expected_save_state": "trashed"],
                    as: OkResponse.self)
            } catch {
                failed.append("\(task.title ?? task.taskId)：\(error.coreMessage)")
            }
        }
        if failed.count < snapshot.count { dataDidChange(Set(ReadDomain.allCases)) }
        if failed.isEmpty {
            showToast("已永久移除 \(snapshot.count) 项")
        } else {
            alertMessage = "部分移除失败：\n" + failed.joined(separator: "\n")
        }
    }

    /// 会话段「清空当前分类」：逐项 purge-session，失败单独报告。
    func purgeAllTrashedSessions(snapshot: [SessionInfo]) async {
        guard !snapshot.isEmpty, actionInFlight == nil else { return }
        actionInFlight = "永久从列表移除"
        defer { actionInFlight = nil }
        var failed: [String] = []
        for session in snapshot {
            guard let taskID = session.taskId, let runID = session.runId else {
                continue
            }
            do {
                _ = try await client.run(
                    "purge-session",
                    payload: ["task_id": taskID, "run_id": runID,
                              "expected_save_state": "trashed"],
                    as: OkResponse.self)
            } catch {
                failed.append("\(session.markerLabel)：\(error.coreMessage)")
            }
        }
        if failed.count < snapshot.count { dataDidChange([.sessions, .trashedSessions, .events]) }
        if failed.isEmpty {
            showToast("已永久移除 \(snapshot.count) 项")
        } else {
            alertMessage = "部分移除失败：\n" + failed.joined(separator: "\n")
        }
    }

    // MARK: - v2 §5.21.1 get-request（待处理详情页）

    /// get-request {request_id} → 请求详情（attempts/allowed_actions/attention_state）。
    func fetchRequestDetail(requestID: String) async throws -> GetRequestResponse {
        let key = DetailReadKey(id: requestID, revision: requestWriteRevision)
        if let current = requestDetailReads[key] { return try await current.value }
        let read = Task {
            defer { requestDetailReads[key] = nil }
            let response = await attempt {
                try await self.client.run("get-request", payload: ["request_id": requestID], as: GetRequestResponse.self)
            }
            guard key.revision == requestWriteRevision else { throw CancellationError() }
            return try response.get()
        }
        requestDetailReads[key] = read
        return try await read.value
    }

    // MARK: - v2 §4.3 运行记录分页/搜索

    func setEventFilters(_ filters: EventFilters) {
        guard filters != eventFilters else { return }
        eventFilters = filters
        invalidateRead(.events)
        cancelEventDebounce()
        guard visibleSection == .runs else { return }
        eventReloadPending = true
        let owner = pageOwner
        eventDebounce = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, owner == pageOwner else { return }
            eventReloadPending = false
            await readDomain(.events, owner: owner)
        }
    }

    private func cancelEventDebounce() {
        eventDebounce?.cancel()
        eventDebounce = nil
        eventReloadPending = false
    }

    private func invalidateEventPage() {
        eventPageVersion += 1
        eventsLoadingMore = false
    }

    var canLoadMoreEvents: Bool {
        visibleSection == .runs && loadedEventFilters == eventFilters
            && !eventReloadPending && !isLoading(.events) && eventsNextBeforeID != nil
    }

    /// 「加载更多」：before_id 游标追加下一页（id DESC 顺序不变）。
    func loadMoreEvents() async {
        guard canLoadMoreEvents, let cursor = eventsNextBeforeID, !eventsLoadingMore else { return }
        let filters = eventFilters
        let version = eventPageVersion
        func ownsPage() -> Bool {
            visibleSection == .runs && filters == eventFilters && version == eventPageVersion
        }
        eventsLoadingMore = true
        defer { if ownsPage() { eventsLoadingMore = false } }
        do {
            let response = try await client.run(
                "list-events",
                payload: eventsPayload(filters, beforeID: cursor),
                as: ListEventsResponse.self)
            guard ownsPage(), eventsNextBeforeID == cursor else { return }
            let incoming = response.events ?? []
            let known = Set(events.map(\.listID))
            events.append(contentsOf: incoming.filter { !known.contains($0.listID) })
            eventsNextBeforeID = response.nextBeforeId
            eventsPaged = true
        } catch {
            if ownsPage(), eventsNextBeforeID == cursor { alertMessage = error.coreMessage }
        }
    }

    // MARK: - v2 §5.22 手动规划链路

    /// fetch-todos {} → {fetched_at, items[]}（只读枚举，不导入任务）。
    func fetchTodos() async throws -> FetchTodosResponse {
        try await client.run("fetch-todos", timeout: 120,
                             as: FetchTodosResponse.self)
    }

    /// 用户显式重新接入，仅恢复待规划状态，不运行规划或自动执行。
    func reconnectTask(taskID: String, expectedSaveState: String) async throws {
        _ = try await client.run("reconnect-task",
                                 payload: ["task_id": taskID,
                                           "expected_save_state": expectedSaveState],
                                 timeout: 120, as: OkResponse.self)
        dataDidChange(Set(ReadDomain.allCases))
    }

    /// prepare-plan-input：重新获取任务核验需求哈希 → 建不可变材料目录。
    func preparePlanInput(taskID: String,
                          expectedRequirementsSha256: String?,
                          localPaths: [String],
                          supplement: String,
                          excludedRemoteIDs: [String]) async throws -> PreparePlanInputResponse {
        var payload: [String: Any] = [
            "task_id": taskID,
            "local_paths": localPaths,
            "supplement": supplement,
            "excluded_remote_ids": excludedRemoteIDs,
        ]
        if let expectedRequirementsSha256 {
            payload["expected_requirements_sha256"] = expectedRequirementsSha256
        }
        return try await client.run("prepare-plan-input", payload: payload,
                                    timeout: 180,
                                    as: PreparePlanInputResponse.self)
    }

    /// start-plans {items:[{input_id, input_sha256, expected_plan_sha256?}]}。
    /// Successful requests stay explicitly user-authorized; engine owns claiming/spawning.
    @discardableResult
    func startPlans(items: [[String: Any]]) async throws -> StartPlansResponse {
        let response = try await client.run("start-plans",
                                            payload: ["items": items],
                                            timeout: 120 * Double(max(1, items.count)),
                                            as: StartPlansResponse.self)
        if (response.results ?? []).contains(where: { $0.succeeded }) {
            // Desktop 请求由原生会话领取，纯 Desktop 批次不拉起本地 CLI。
            if items.contains(where: { ($0["planner_backend"] as? String) != "codex_desktop" }) {
                kickPlanner()
            }
            dataDidChange()
        }
        return response
    }

    /// Refresh engine supervision after a manual planning action; core owns single flight.
    func kickPlanner() {
        executorScheduler?.runPlanner()
    }

    func retainedExecutionAnswerStores(taskID: String, excluding identity: [String]?) -> [ExecutionAnswerStore] {
        executionAnswerDrafts.values.filter {
            $0.taskID == taskID && $0.dirty && $0.question.identity != identity
        }.sorted { $0.question.openedAt < $1.question.openedAt }
    }

    func stopExecution(taskID: String, runID: String, operationID: String) async {
        let key = [taskID, runID]
        let frozenOperation = executionStopOperations[key] ?? operationID
        executionStopOperations[key] = frozenOperation
        await perform("停止本轮") {
            let response = try await self.client.run("stop-execution", payload: [
                "task_id": taskID, "run_id": runID, "operation_id": frozenOperation,
            ], as: ExecutionQuestionCommandResponse.self)
            switch response.status {
            case "stopped": return "本轮已停止，工作树和执行记录已保留"
            case "unknown": return "停止结果尚未确认；刷新后可重新核对"
            default: return "停止请求已提交，等待本轮终态"
            }
        }
    }

    func executionAnswerStore(taskID: String, question: ExecutionQuestion, readOnly: Bool) -> ExecutionAnswerStore {
        let key = [taskID] + question.identity
        if let store = executionAnswerDrafts[key] { return store }
        let store = ExecutionAnswerStore(taskID: taskID, question: question, readOnly: readOnly,
            command: { [weak self] command, payload in
                guard let self else { throw CoreError.coreMissing }
                return try await self.client.run(command, payload: payload, as: ExecutionQuestionCommandResponse.self)
            }, reconnect: { [weak self] in
                guard let self else { throw CoreError.coreMissing }
                if let verificationID = question.verificationId, let context = question.contextSha256 {
                    _ = try await self.client.run("reconcile-release-verification-answers", payload: [
                        "task_id": taskID, "verification_id": verificationID, "expected_context_sha256": context,
                        "request_id": question.requestId, "questions_sha256": question.questionsSha256,
                    ])
                } else {
                    _ = try await self.client.run("round-observe", payload: ["task_id": taskID, "run_id": question.runId])
                }
            }, refresh: { [weak self] in
                guard let self else { return nil }
                self.dataDidChange()
                let (detail, _) = try await self.fetchDetail(taskID: taskID)
                return question.isReleaseVerification ? detail.releaseVerificationQuestion : detail.executionQuestion
            })
        executionAnswerDrafts[key] = store
        return store
    }

    func planAnswerStore(taskID: String, clarification: PlanClarification) -> PlanAnswerStore {
        let key = "\(taskID)/\(clarification.id)"
        // A changed task must not hide an unconfirmed submit or an unsaved stale draft.
        if let stale = expiredPlanAnswerStore(taskID: taskID) { return stale }
        if let store = planAnswerDrafts[key] { return store }
        let store = PlanAnswerStore(clarification: clarification, save: { [weak self] snapshot in
            guard let self else { throw CoreError.coreMissing }
            _ = try await self.client.run("save-plan-answers", payload: [
                "task_id": taskID, "clarification_id": clarification.id,
                "answers": snapshot.answers.map(\.payload), "supplement": snapshot.supplement,
            ])
        }, submit: { [weak self] snapshot, operationID in
            guard let self else { throw CoreError.coreMissing }
            let response = try await self.client.run("submit-plan-answers", payload: [
                "task_id": taskID, "clarification_id": clarification.id,
                "answers": snapshot.answers.map(\.payload), "supplement": snapshot.supplement,
                "operation_id": operationID,
            ], as: SubmitPlanAnswersResponse.self)
            guard response.ok else { throw CoreError.badOutput("规划作答未确认成功") }
            return response
        }, didSubmit: { [weak self] in
            guard let self else { return }
            self.showToast("答案已保存，等待继续规划")
            self.kickPlanner()
            self.dataDidChange()
        }, refresh: { [weak self] in await self?.refreshCurrentPage() })
        planAnswerDrafts[key] = store
        return store
    }

    func expiredPlanAnswerStore(taskID: String) -> PlanAnswerStore? {
        planAnswerDrafts.first(where: {
            $0.key.hasPrefix("\(taskID)/")
                && ($0.value.awaitingReceipt || ($0.value.isStale && $0.value.dirty))
        })?.value
    }

    func discardStalePlanAnswers(taskID: String, store: PlanAnswerStore) async throws {
        // Verify that new detail is readable before honoring the explicit discard.
        _ = try await fetchDetail(taskID: taskID)
        store.discardExpiredDraft()
        planAnswerDrafts = planAnswerDrafts.filter { $0.value !== store }
        objectWillChange.send()
        detailRevision += 1
    }

    /// Called before application termination; a failed save keeps the app open.
    func flushPlanAnswerDrafts() async throws {
        for store in executionAnswerDrafts.values {
            if !(await store.finishForExit()) {
                throw CoreError.badOutput("执行答案草稿尚未保存：\(store.error ?? "请重试保存")")
            }
        }
        for (key, store) in Array(planAnswerDrafts) {
            if !(await store.saveNow()) {
                let taskID = String(key.prefix { $0 != "/" })
                throw CoreError.badOutput("任务「\(taskTitle(for: taskID))」的规划答案草稿尚未保存：\(store.error ?? "请重试保存")")
            }
        }
        for (key, store) in Array(reviewResolutionDrafts) where store.submitting || store.awaitingReceipt
            || store.preparing || store.awaitingPreparationReceipt {
            if !(await store.confirmReceipt()) {
                let taskID = String(key.prefix { $0 != "/" })
                throw CoreError.badOutput("任务「\(taskTitle(for: taskID))」的补充评审结果尚未确认：\(store.error ?? "请重试确认")")
            }
        }
        for (key, store) in Array(verificationCheckOperations) where store.hasPendingOperation {
            if !(await store.confirmReceipt()) {
                let taskID = String(key.prefix { $0 != "/" })
                throw CoreError.badOutput("任务「\(taskTitle(for: taskID))」的验证检查结果尚未确认：\(store.error ?? store.feedback ?? "请确认运行结果")")
            }
        }
    }

    /// 打开规划面板（任务详情/请求详情的 prepare_plan、fetch_todos 入口）。
    func openPlanning(focusTaskID: String? = nil) {
        planningFocusTaskID = focusTaskID
        planningPresented = true
    }

    // MARK: - v2.1 §5.22.6 Codex 规划配置

    /// get-planner-config 缓存（设置页 + 规划面板摘要共用）。
    @Published var plannerConfig: GetPlannerConfigResponse?
    /// planner-capabilities 缓存（服务商/认证/模型目录，只读展示）。
    @Published var plannerCapabilities: PlannerCapabilitiesResponse?
    /// §5.33：Magpie 接管状态（magpie-agent，只读、脱敏）。
    @Published var magpieAgent: MagpieAgentResponse?

    /// 接管生效时规划/评审模型由 Magpie 的 Agents 页决定，本机不再配置。
    var magpieActive: Bool { magpieAgent?.active == true }

    /// 读取 Magpie 接管状态（best-effort：失败保留上次结果，不进 plannerError）。
    func loadMagpieAgent() async {
        if case .success(let value) = await attempt({
            try await self.client.run("magpie-agent", as: MagpieAgentResponse.self)
        }) {
            magpieAgent = value
        }
    }
    @Published var plannerLoading = false
    @Published var plannerSaving = false
    /// 读取失败原文（保留已有内容 + 重试，ui-spec §6）。
    @Published var plannerError: String?

    /// 某组（standard/review_fix）生效值：已保存优先，回落 defaults。
    func plannerEffective(_ group: String) -> PlannerGroupConfig? {
        plannerConfig?.effective(group)
    }

    /// 规划面板摘要：首次进入时读取一次（轻量 best-effort，失败下轮重试）。
    func loadPlannerConfig() async {
        guard plannerConfig == nil else { return }
        if case .success(let response) = await attempt({
            try await self.client.run("get-planner-config",
                                      as: GetPlannerConfigResponse.self)
        }) {
            plannerConfig = response
        }
    }

    /// 运行端页读取与「编辑 · 规划」面板重试：并发拉取 get-planner-config +
    /// planner-capabilities；失败保留已有内容并给错误原文。
    func refreshPlannerConfig() async {
        guard !plannerLoading else { return }
        plannerLoading = true
        defer { plannerLoading = false }
        async let configResult = attempt {
            try await self.client.run("get-planner-config",
                                      as: GetPlannerConfigResponse.self)
        }
        async let capsResult = attempt {
            try await self.client.run("planner-capabilities",
                                      as: PlannerCapabilitiesResponse.self)
        }
        async let magpieResult = attempt {
            try await self.client.run("magpie-agent", as: MagpieAgentResponse.self)
        }
        let (c, caps, magpie) = await (configResult, capsResult, magpieResult)
        if case .success(let v) = magpie { magpieAgent = v }
        var error: String? = nil
        if case .success(let v) = c { plannerConfig = v }
        else if case .failure(let e) = c { error = e.coreMessage }
        if case .success(let v) = caps { plannerCapabilities = v }
        else if case .failure(let e) = caps { error = error ?? e.coreMessage }
        plannerError = error
    }

    /// 保存 set-planner-config：§5.24.1 形状——
    /// codex 分支 {backend:"codex", standard, review_fix, default_method?}；
    /// pi_desktop 分支 {backend:"pi_desktop", pi_desktop:{五字段}}（不提交
    /// 无关 Codex 组草稿，也不提交 default_method——Plus 只支持 builtin）。
    /// 成功 toast + 更新缓存；失败返回核心 error 原文（调用方红字展示，
    /// 草稿不动）。default_method 仅在核心回传该字段时携带（旧核心拒收未知
    /// 字段，故不带）。
    @discardableResult
    func savePlannerConfig(backend: String,
                           standard: PlannerGroupConfig,
                           reviewFix: PlannerGroupConfig,
                           defaultMethod: String? = nil,
                           piDesktop: ExecPiDesktopConfig? = nil,
                           claude: CLIModelConfig? = nil,
                           qoder: CLIModelConfig? = nil) async -> String? {
        guard !plannerSaving else { return "正在保存规划配置" }
        plannerSaving = true
        defer { plannerSaving = false }
        do {
            var payload: [String: Any] = ["backend": backend]
            if backend == "codex_desktop" {
                payload["default_method"] = defaultMethod ?? "builtin"
            } else if backend == "pi_desktop" {
                guard let piDesktop, piDesktop.isComplete else {
                    return "Plus 规划配置需要完整的五字段（权限固定 ask）"
                }
                payload["pi_desktop"] = piDesktop.fields
            } else if backend == "qoder" {
                guard let model = qoder?.model, let effort = qoder?.reasoningEffort else {
                    return "请填写 Qoder 模型与思考等级"
                }
                if let issue = CLIModelConfig.qoderIssue(model: model, reasoningEffort: effort) { return issue }
                guard (defaultMethod ?? "builtin") == "builtin" else {
                    return "Qoder 仅支持内置规划，请调整默认规划方式。"
                }
                payload["qoder"] = ["model": model, "reasoning_effort": effort]
                payload["default_method"] = "builtin"
            } else if backend == "claude" {
                guard let model = claude?.model, let effort = claude?.effort,
                      !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return "请填写 Claude 模型与思考等级"
                }
                payload["claude"] = ["model": model, "effort": effort]
                payload["default_method"] = "builtin"
            } else {
                payload["standard"] = standard.fields
                payload["review_fix"] = reviewFix.fields
                if let defaultMethod,
                   plannerConfig?.supportsDefaultMethod == true {
                    payload["default_method"] = defaultMethod
                }
            }
            let response = try await client.run(
                "set-planner-config",
                payload: payload,
                as: GetPlannerConfigResponse.self)
            plannerConfig = GetPlannerConfigResponse(
                config: response.config,
                defaults: response.defaults ?? plannerConfig?.defaults,
                updatedAt: response.updatedAt,
                defaultsMethod: response.defaultsMethod
                    ?? plannerConfig?.defaultsMethod)
            showToast("已保存规划配置（仅影响新规划请求）")
            return nil
        } catch {
            return error.coreMessage
        }
    }

    /// §5.24.1：生效规划运行端（已保存 config 优先；缺省 codex）。
    var plannerEffectiveBackend: String {
        plannerConfig?.config?.effectiveBackend ?? "codex"
    }

    /// §5.24.2：已保存的 Plus 规划五字段（无桌面块 → nil）。
    var plannerPlusConfig: ExecPiDesktopConfig? {
        plannerConfig?.config?.piDesktop
    }

    // MARK: - Desktop 正式队列

    @Published private(set) var desktopQueueInFlight = false
    @Published private(set) var desktopQueueStatus: DesktopQueueStatusResponse?
    @Published private(set) var desktopQueueError: String?

    func refreshDesktopQueue() async {
        await runDesktopQueueCommand("desktop-queue-status", payload: [:])
    }

    func setDesktopQueueEnabled(_ enabled: Bool) async {
        await runDesktopQueueCommand("set-desktop-queue-config", payload: ["enabled": enabled])
    }

    private func runDesktopQueueCommand(_ command: String, payload: [String: Any]) async {
        guard !desktopQueueInFlight else { return }
        desktopQueueInFlight = true
        desktopQueueError = nil
        defer { desktopQueueInFlight = false }
        do {
            desktopQueueStatus = try await client.run(
                command, payload: payload, as: DesktopQueueStatusResponse.self)
        } catch {
            desktopQueueError = error.coreMessage
        }
    }

    // MARK: - Codex 原生定时检查（本地兼容适配）

    @Published private(set) var desktopAutomationInFlight = false
    @Published private(set) var desktopAutomationStatus: DesktopAutomationStatusResponse?
    @Published private(set) var desktopAutomationError: String?

    func refreshDesktopAutomation() async {
        guard !desktopAutomationInFlight else { return }
        desktopAutomationInFlight = true
        desktopAutomationError = nil
        defer { desktopAutomationInFlight = false }
        do {
            desktopAutomationStatus = try await client.run(
                "desktop-automation-status", as: DesktopAutomationStatusResponse.self)
        } catch {
            desktopAutomationStatus = nil
            desktopAutomationError = error.coreMessage
        }
    }

    func setDesktopAutomation(_ role: DesktopAutomationRole, enabled: Bool) async {
        guard !desktopAutomationInFlight,
              let current = desktopAutomationStatus,
              current.supported else { return }
        let roleStatus = current.roles.status(for: role)
        guard roleStatus.controllable, roleStatus.enabled != nil,
              ["ACTIVE", "PAUSED"].contains(roleStatus.status) else { return }
        await runDesktopAutomationMutation("set-desktop-automation", payload: [
            "role": role.rawValue, "enabled": enabled, "expected_status": roleStatus.status])
    }

    func setDesktopAutomationSchedule(_ role: DesktopAutomationRole,
                                      schedule: DesktopAutomationStatusResponse.Schedule) async {
        guard !desktopAutomationInFlight,
              let current = desktopAutomationStatus, current.supported else { return }
        let roleStatus = current.roles.status(for: role)
        guard roleStatus.controllable, roleStatus.scheduleEditable,
              ["ACTIVE", "PAUSED"].contains(roleStatus.status),
              let rrule = roleStatus.rrule, let schedulePayload = schedule.payload else { return }
        await runDesktopAutomationMutation("set-desktop-automation-schedule", payload: [
            "role": role.rawValue, "schedule": schedulePayload,
            "expected_status": roleStatus.status, "expected_rrule": rrule])
    }

    func openDesktopAutomation(_ role: DesktopAutomationRole) {
        guard let url = desktopAutomationStatus?.roles.status(for: role).nativeAutomationURL else {
            desktopAutomationError = "没有可打开的 Codex 原生任务，请检查任务绑定。"
            return
        }
        if !NSWorkspace.shared.open(url) {
            desktopAutomationError = "无法打开 Codex 原生任务，请在 Codex 中打开对应定时任务。"
        }
    }

    private func runDesktopAutomationMutation(_ command: String, payload: [String: Any]) async {
        desktopAutomationInFlight = true
        desktopAutomationError = nil
        defer { desktopAutomationInFlight = false }
        do {
            desktopAutomationStatus = try await client.run(
                command, payload: payload, as: DesktopAutomationStatusResponse.self)
        } catch {
            desktopAutomationError = error.coreMessage
            // 写入失败后重新读文件；不能让旧开关状态冒充实际结果。
            do {
                desktopAutomationStatus = try await client.run(
                    "desktop-automation-status", as: DesktopAutomationStatusResponse.self)
            } catch {
                desktopAutomationStatus = nil
                desktopAutomationError = (desktopAutomationError ?? "修改定时任务失败")
                    + "；重新读取失败：" + error.coreMessage
            }
        }
    }

    // MARK: - v4 §5.24.2 Review 能力（review-capabilities）

    /// review-capabilities 缓存：pi / pi_desktop 两分支就绪态（只读）。
    @Published var reviewCapabilities: ReviewCapabilitiesResponse?
    @Published var reviewCapabilitiesLoading = false
    @Published var reviewCapabilitiesError: String?
    /// 在途响应归属守卫：旧响应不得覆盖新结果。
    private var reviewCapsGeneration = 0

    /// 读取 review-capabilities（旧核心未注册该命令 → 只记错误，不阻断保存）。
    func refreshReviewCapabilities() async {
        reviewCapsGeneration += 1
        let generation = reviewCapsGeneration
        reviewCapabilitiesLoading = true
        defer {
            if generation == reviewCapsGeneration {
                reviewCapabilitiesLoading = false
            }
        }
        do {
            let response = try await client.run(
                "review-capabilities", as: ReviewCapabilitiesResponse.self)
            guard generation == reviewCapsGeneration else { return }
            reviewCapabilities = response
            reviewCapabilitiesError = nil
        } catch {
            guard generation == reviewCapsGeneration else { return }
            reviewCapabilitiesError = error.coreMessage
        }
    }
    // MARK: - v2 §5.22.4 确认并安排执行（confirm_dispatch）

    /// enqueue {task_id, kind:"dispatch", confirm_plan:true, expected_plan_sha256}：
    /// 同事务复核计划哈希 → 建 dispatch 请求 → 解除 plan_execution_hold。
    /// 冲突（旧哈希/并发修改）展示核心 error 原文。
    func confirmDispatch(taskID: String, planSha256: String?) async {
        await perform("确认并安排执行") {
            var payload: [String: Any] = [
                "task_id": taskID, "kind": "dispatch", "confirm_plan": true,
            ]
            if let planSha256 { payload["expected_plan_sha256"] = planSha256 }
            let response = try await self.client.run(
                "enqueue", payload: payload, as: EnqueueResponse.self)
            if response.deduplicated == true { return "已有相同请求在队列中" }
            return "已确认并安排执行"
        }
    }

    // MARK: - 批量整理执行 (T1-T2)

    /// 执行批量整理（归档或移入回收站）
    /// - Parameters:
    ///   - tasks: 目标处理任务集合（已过资格复核）
    ///   - skippedTasks: 预先跳过的受限任务集合及其原因
    ///   - action: 归档 / 移入回收站
    /// - Returns: 成功处理的任务 ID 集合
    @discardableResult
    func executeBatchOrganize(tasks targetTasks: [TaskSummary],
                             skippedTasks: [(task: TaskSummary, reason: String)],
                             action: BatchAction) async -> Set<String> {
        guard !batchInProgress else { return [] }
        batchInProgress = true
        actionInFlight = "批量\(action.verb)中"
        defer {
            batchInProgress = false
            batchProgressText = nil
            actionInFlight = nil
        }

        var results: [BatchItemResult] = []
        for skipped in skippedTasks {
            results.append(BatchItemResult(
                taskId: skipped.task.taskId,
                title: skipped.task.title ?? skipped.task.taskId,
                outcome: .skipped(reason: skipped.reason)
            ))
        }

        var successfulTaskIds = Set<String>()
        var fatalErrorStopped = false
        var fatalReason = ""
        let command = action == .archive ? "archive-task" : "trash-task"

        for (index, task) in targetTasks.enumerated() {
            if fatalErrorStopped {
                results.append(BatchItemResult(
                    taskId: task.taskId,
                    title: task.title ?? task.taskId,
                    outcome: .unexecuted(reason: "前序操作遇到网络或核心异常中断（\(fatalReason)）")
                ))
                continue
            }

            batchProgressText = "正在处理 \(index + 1)/\(targetTasks.count)"

            do {
                _ = try await client.run(command,
                                         payload: [
                                            "task_id": task.taskId,
                                            "expected_save_state": "active"
                                         ],
                                         as: OkResponse.self)
                results.append(BatchItemResult(
                    taskId: task.taskId,
                    title: task.title ?? task.taskId,
                    outcome: .succeeded
                ))
                successfulTaskIds.insert(task.taskId)
            } catch {
                let isFatal: Bool
                if let coreErr = error as? CoreError {
                    switch coreErr {
                    case .coreMissing, .launchFailed, .timedOut, .badOutput:
                        isFatal = true
                    case .exited:
                        isFatal = false
                    }
                } else {
                    isFatal = true
                }

                if isFatal {
                    fatalErrorStopped = true
                    fatalReason = error.coreMessage
                    results.append(BatchItemResult(
                        taskId: task.taskId,
                        title: task.title ?? task.taskId,
                        outcome: .unconfirmed(reason: error.coreMessage)
                    ))
                } else {
                    // 业务冲突继续处理其他项
                    results.append(BatchItemResult(
                        taskId: task.taskId,
                        title: task.title ?? task.taskId,
                        outcome: .failed(reason: error.coreMessage)
                    ))
                }
            }
        }

        batchProgressText = "正在刷新看板与列表..."
        let previousBanner = banner
        if !successfulTaskIds.isEmpty {
            let domains = dataDidChange(Set(ReadDomain.allCases), refresh: false)
            await readPage(domains, owner: pageOwner)
        }

        var refreshFailedMsg: String? = nil
        if banner != nil && banner != previousBanner {
            refreshFailedMsg = banner?.message ?? "刷新数据失败，但已成功的操作已保存生效"
        }

        batchReport = BatchReport(action: action, items: results, refreshFailedMessage: refreshFailedMsg)
        return successfulTaskIds
    }

    // MARK: - 显示辅助

    func taskTitle(for taskID: String?) -> String {
        guard let taskID else { return "（无任务）" }
        if let task = tasks.first(where: { $0.taskId == taskID }) { return task.title ?? taskID }
        // 归档/回收站任务不在看板数据里，会话列表仍要显示标题
        for list in [archivedTasks, trashedTasks] {
            if let task = list.first(where: { $0.taskId == taskID }) { return task.title ?? taskID }
        }
        return taskID
    }

    nonisolated static func actionLabel(_ action: String) -> String {
        switch action {
        case "enqueue": return "安排下一步"
        case "retry": return "重试派发"
        case "answer_plan_questions": return "回答问题"
        case "answer_execution_questions": return "回答执行问题"
        case "answer_release_verification_questions": return "回答补验证问题"
        case "skip_execution_questions": return "全部跳过并继续"
        case "skip_release_verification_questions": return "全部跳过并继续"
        case "stop_execution": return "停止本轮"
        case "restore": return "恢复原任务"
        case "accept_duplicate": return "接受可能重复，重新派发"
        case "mark_sent": return "登记已发出"
        case "replan": return "重新规划"
        case "resume": return "继续"
        case "accept_verification": return "接受验证结果"
        case "revert_engine_fix": return "撤回自动补救"
        case "reverify": return "重新核验验证证据"
        case "retry_verification": return "让 Plus 重新执行并验证"
        case "release_lost": return "释放失联请求"
        case "mark_done": return "登记完成"
        case "dismiss": return "清除阻塞标记"
        case "recover_review": return "恢复评审阶段"
        case "rerun_checks": return "重跑失败检查"
        case "recheck": return "重新校验"
        case "closeout_parent": return "校验并完成"
        case "confirm_closeout": return "确认收口"
        case "continue_delivery": return "继续交付"
        case "sync_release": return "核对发布结果"
        case "archive": return "归档"
        case "trash": return "移入回收站"
        case "resume-auto": return "恢复自动推进"
        // v2 §5.22：手动规划链路与确认闸。
        case "prepare_plan": return "准备规划"
        case "confirm_dispatch": return "确认并安排执行"
        case "fetch_todos": return "重新获取 To Do"
        case "view": return "查看关联"
        case "set-priority": return "调整顺序"
        case "cancel-request": return "终止排队计划"
        case "force-purge-session": return "强制删除残留会话"
        // v2 §5.20：终态永久移除（回收站内）。purge 为任务级动作词。
        case "purge", "purge-task", "purge-session": return "永久从列表移除"
        default: return action
        }
    }
    // MARK: - 工作树（KP-WT01，protocol §5.29.6）

    @Published var worktreeConfig: WorktreeConfigDTO?
    @Published var worktreeConfigError: String?
    @Published var worktreeConfigLoading = false

    /// 只读配置与占用。`measure` 才统计目录大小（4 GB 级时略慢），步骤页可先不测。
    func loadWorktreeConfig(measure: Bool = false) async {
        guard !worktreeConfigLoading else { return }
        worktreeConfigLoading = true
        defer { worktreeConfigLoading = false }
        do {
            worktreeConfig = try await client.run("worktree-config",
                                                  payload: ["measure": measure],
                                                  timeout: 120,
                                                  as: WorktreeConfigDTO.self)
            worktreeConfigError = nil
        } catch {
            worktreeConfigError = error.coreMessage
        }
    }

    func setWorktreeRetentionDays(_ days: Int) async throws {
        _ = try await client.run("set-config", payload: ["worktree_retention_days": days])
        await loadWorktreeConfig()
    }

    func setWorktreeConcurrencyLimit(_ limit: Int) async throws {
        _ = try await client.run("set-config", payload: ["worktree_concurrency_limit": limit])
        await loadWorktreeConfig()
    }

    /// kp-rt01：评审阶段单轮上限（秒，300–14400）；写后刷新 overview 设置域。
    /// 不传 null：界面上「跟随执行端」由不写入保持，恢复缺省等于写执行端缺省值。
    func setReviewTimeoutSeconds(_ seconds: Int) async throws {
        _ = try await client.run("set-config", payload: ["review_timeout_seconds": seconds])
        // 设置页可见域是 overview（AppViewModel.visibleDomains 的 .settings 分支）。
        dataDidChange([.overview])
    }

    /// 位置迁移走核心的离线 relocate：先预览拿审计指纹，再带 confirm 执行。
    func previewWorktreeRelocate(destination: String, backupDir: String, operationId: String) async throws -> WorktreeRelocatePreviewDTO {
        guard let source = worktreeConfig?.worktreesRoot else {
            throw CoreError.badOutput("尚未读取工作树位置")
        }
        return try await client.run("worktree-relocate", payload: [
            "source_root": source,
            "destination_root": destination,
            "backup_dir": backupDir,
            "operation_id": operationId,
            "dry_run": true,
        ], timeout: 300, as: WorktreeRelocatePreviewDTO.self)
    }

    func confirmWorktreeRelocate(destination: String, backupDir: String, operationId: String,
                                 expectedAuditSha256: String) async throws -> WorktreeRelocatePreviewDTO {
        guard let source = worktreeConfig?.worktreesRoot else {
            throw CoreError.badOutput("尚未读取工作树位置")
        }
        let result = try await client.run("worktree-relocate", payload: [
            "source_root": source,
            "destination_root": destination,
            "backup_dir": backupDir,
            "operation_id": operationId,
            "dry_run": false,
            "confirm": true,
            "expected_audit_sha256": expectedAuditSha256,
        ], timeout: 900, as: WorktreeRelocatePreviewDTO.self)
        await loadWorktreeConfig(measure: true)
        return result
    }
}

// BEGIN PLAN ANSWER STORE
/// Lives in the app model so tab changes and periodic detail reads cannot discard edits.
@MainActor
final class PlanAnswerStore: ObservableObject {
    let clarification: PlanClarification
    @Published private(set) var snapshot: PlanAnswerSnapshot
    @Published private(set) var saving = false
    @Published private(set) var submitting = false
    @Published private(set) var submitted = false
    @Published private(set) var awaitingReceipt = false
    @Published private(set) var error: String?
    @Published private(set) var isStale = false
    @Published private(set) var feedback: String?
    private var revision = 0
    private var savedRevision = 0
    private var debounce: Task<Void, Never>?
    private var saveTask: Task<Bool, Never>?
    private var submitTask: Task<Void, Never>?
    private var operation: (snapshot: PlanAnswerSnapshot, id: String)?
    private let save: (PlanAnswerSnapshot) async throws -> Void
    private let send: (PlanAnswerSnapshot, String) async throws -> SubmitPlanAnswersResponse
    private let didSubmit: () async -> Void
    private let refresh: () async -> Void

    init(clarification: PlanClarification,
         save: @escaping (PlanAnswerSnapshot) async throws -> Void,
         submit: @escaping (PlanAnswerSnapshot, String) async throws -> SubmitPlanAnswersResponse,
         didSubmit: @escaping () async -> Void,
         refresh: @escaping () async -> Void) {
        self.clarification = clarification
        snapshot = PlanAnswerSnapshot(answers: clarification.savedAnswers,
                                      supplement: clarification.supplement ?? "")
        self.save = save
        send = submit
        self.didSubmit = didSubmit
        self.refresh = refresh
    }

    var dirty: Bool { revision != savedRevision }
    var inputsLocked: Bool { submitting || submitted || isStale || awaitingReceipt }
    var canSubmit: Bool {
        !submitted && !submitting && (!isStale || awaitingReceipt)
            && !clarification.questions.isEmpty
            && clarification.questions.allSatisfy { $0.isAnswered(by: answer($0.id)) }
    }

    func answer(_ questionID: String) -> PlanAnswer? {
        snapshot.answers.first { $0.questionId == questionID }
    }

    func setOption(_ optionID: String?, questionID: String) {
        var value = answer(questionID) ?? PlanAnswer(questionId: questionID, optionId: nil, text: nil)
        value.optionId = optionID
        if optionID != "custom" { value.text = nil }
        setAnswer(value)
    }

    func setText(_ text: String, questionID: String) {
        var value = answer(questionID) ?? PlanAnswer(questionId: questionID, optionId: nil, text: nil)
        value.text = text
        setAnswer(value)
    }

    private func setAnswer(_ value: PlanAnswer) {
        guard !inputsLocked else { return }
        let answers = clarification.questions.compactMap { question -> PlanAnswer? in
            let answer = question.id == value.questionId ? value : self.answer(question.id)
            guard let answer, answer.optionId != nil || !(answer.text ?? "").isEmpty else { return nil }
            return answer
        }
        update(PlanAnswerSnapshot(answers: answers, supplement: snapshot.supplement))
    }

    func setSupplement(_ text: String) {
        guard !inputsLocked else { return }
        update(PlanAnswerSnapshot(answers: snapshot.answers, supplement: text))
    }

    private func update(_ next: PlanAnswerSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        revision += 1
        error = nil
        feedback = nil
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            _ = await self?.saveNow()
        }
    }

    /// Save the newest revision, waiting for any older write before issuing another.
    /// Also used by close/quit, rather than cancelling the in-flight core process.
    @discardableResult
    func saveNow() async -> Bool {
        debounce?.cancel()
        debounce = nil
        if let submitTask { await submitTask.value }
        if submitted { return true }
        if awaitingReceipt {
            // The server may already have queued planning. Never send a draft write
            // until the original operation has a definitive acknowledgement.
            submit()
            if let recovery = submitTask { await recovery.value }
            return submitted
        }
        while let inFlight = saveTask {
            if !(await inFlight.value) { return false }
        }
        // A submit can begin while we await an older draft write.
        if submitting || awaitingReceipt || submitted { return await saveNow() }
        guard dirty else { return true }
        guard !isStale else { return false }
        let value = snapshot
        let savingRevision = revision
        saving = true
        let pending = Task { [weak self] () -> Bool in
            guard let self else { return false }
            defer { self.saveTask = nil; self.saving = false }
            do {
                try await self.save(value)
                self.savedRevision = savingRevision
                if self.revision == savingRevision {
                    self.error = nil
                    self.feedback = "草稿已保存"
                }
                return true
            } catch {
                self.record(error)
                return false
            }
        }
        saveTask = pending
        guard await pending.value else { return false }
        // Edits made during the write must not be left behind by closing the view.
        if dirty { return await saveNow() }
        return true
    }

    func submit() {
        guard canSubmit else { return }
        submitting = true
        error = nil
        feedback = nil
        debounce?.cancel()
        debounce = nil
        let value = awaitingReceipt ? operation!.snapshot : snapshot
        if operation?.snapshot != value { operation = (value, UUID().uuidString) }
        let operationID = operation!.id
        submitTask = Task { [weak self] in
            guard let self else { return }
            defer { self.submitting = false; self.submitTask = nil }
            if let saving = self.saveTask { _ = await saving.value }
            do {
                _ = try await self.send(value, operationID)
                self.submitted = true
                self.awaitingReceipt = false
                self.savedRevision = self.revision
                self.error = nil
                self.isStale = false
                self.feedback = "答案已保存，等待继续规划"
                await self.didSubmit()
            } catch {
                self.awaitingReceipt = self.hasUnknownSubmitResult(error)
                self.record(error)
                if self.awaitingReceipt {
                    self.feedback = "提交结果待确认，请重试确认"
                }
            }
        }
    }

    func reload() async { await refresh() }

    func discardExpiredDraft() {
        guard isStale && !awaitingReceipt else { return }
        savedRevision = revision
    }

    func showFailure(_ failure: Error) { record(failure) }

    private func hasUnknownSubmitResult(_ failure: Error) -> Bool {
        guard let core = failure as? CoreError else { return true }
        switch core {
        case .timedOut, .badOutput, .launchFailed: return true
        // A missing core during recovery says nothing about the earlier commit.
        case .coreMissing: return awaitingReceipt
        // An unframed process exit is not a definite protocol rejection.
        case .exited(_, _, let code):
            return code?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        }
    }

    private func record(_ failure: Error) {
        if case CoreError.exited(_, _, let code) = failure, code == "conflict" || code == "not_found" {
            isStale = true
        }
        error = failure.coreMessage
        feedback = nil
    }
}
// END PLAN ANSWER STORE

// BEGIN REVIEW RESOLUTION STORE
enum ReviewResolutionError: LocalizedError {
    case operationBusy
    var errorDescription: String? { "另一项操作正在进行，请稍后再试" }
}

/// 保存本轮材料及回执身份，关闭 sheet、切换页或刷新不会丢弃未确认提交。
@MainActor
final class ReviewResolutionStore: ObservableObject {
    let resolution: ReviewResolution
    @Published private(set) var snapshot = ReviewEvidenceSnapshot()
    @Published private(set) var submitting = false
    @Published private(set) var preparing = false
    @Published private(set) var submitted = false
    @Published private(set) var prepared = false
    @Published private(set) var awaitingReceipt = false
    @Published private(set) var awaitingPreparationReceipt = false
    @Published private(set) var isStale = false
    @Published private(set) var error: String?
    @Published private(set) var feedback: String?
    private var operation: (snapshot: ReviewEvidenceSnapshot, id: String)?
    private var submitTask: Task<Void, Never>?
    private var prepareTask: Task<Bool, Never>?
    private let send: (ReviewEvidenceSnapshot, String) async throws -> SupplementReviewResponse
    private let prepare: () async throws -> Void
    private let didSubmit: () async -> Void
    private let didPrepare: () async -> Void
    private let refresh: () async -> Void

    init(resolution: ReviewResolution, prepare: @escaping () async throws -> Void,
         submit: @escaping (ReviewEvidenceSnapshot, String) async throws -> SupplementReviewResponse,
         didSubmit: @escaping () async -> Void, didPrepare: @escaping () async -> Void,
         refresh: @escaping () async -> Void) {
        self.resolution = resolution
        self.prepare = prepare
        send = submit
        self.didSubmit = didSubmit
        self.didPrepare = didPrepare
        self.refresh = refresh
    }

    var inputsLocked: Bool {
        submitting || preparing || awaitingReceipt || awaitingPreparationReceipt || submitted || prepared || isStale
    }
    var hasPendingOperation: Bool {
        !submitted && !prepared && (submitting || preparing || awaitingReceipt || awaitingPreparationReceipt)
    }
    var canSubmit: Bool {
        !submitting && !preparing && !submitted && !prepared && !awaitingPreparationReceipt
            && (awaitingReceipt || (!isStale && resolution.canAddEvidence && snapshot.hasContent))
    }
    var canPrepare: Bool {
        !submitting && !preparing && !submitted && !prepared && !awaitingReceipt
            && (awaitingPreparationReceipt || (!isStale && resolution.canPrepareRepair))
    }

    func setText(_ text: String) {
        guard !inputsLocked else { return }
        snapshot.text = text
        error = nil
    }
    func addPaths(_ paths: [String]) {
        guard !inputsLocked else { return }
        for path in paths where !snapshot.localPaths.contains(path) { snapshot.localPaths.append(path) }
        error = nil
    }
    func removePath(_ path: String) {
        guard !inputsLocked else { return }
        snapshot.localPaths.removeAll { $0 == path }
        error = nil
    }

    func observe(current: ReviewResolution?, canResolve: Bool) {
        guard !submitted && !prepared && !submitting && !preparing
                && !awaitingReceipt && !awaitingPreparationReceipt else { return }
        if !canResolve || current != resolution {
            isStale = true
            error = "评审报告或任务轮次已变化。原输入已保留，请刷新并查看当前任务后再处理。"
        }
    }

    func prepareRepair() async -> Bool {
        guard canPrepare else { return false }
        preparing = true
        error = nil
        feedback = nil
        let pending = Task { [weak self] () -> Bool in
            guard let self else { return false }
            defer { self.preparing = false; self.prepareTask = nil }
            do {
                try await self.prepare()
                self.prepared = true
                self.awaitingPreparationReceipt = false
                self.feedback = "已准备修复规划，请核对材料后继续"
                await self.didPrepare()
                return true
            } catch {
                self.awaitingPreparationReceipt = self.unknownResult(error, wasAwaiting: self.awaitingPreparationReceipt)
                self.record(error)
                if self.awaitingPreparationReceipt { self.feedback = "准备结果待确认，请重试确认；不会自动开始规划。" }
                return false
            }
        }
        prepareTask = pending
        return await pending.value
    }

    func submit() {
        guard canSubmit else { return }
        submitting = true
        error = nil
        feedback = nil
        let value = awaitingReceipt ? operation!.snapshot : snapshot
        if operation?.snapshot != value { operation = (value, UUID().uuidString) }
        let operationID = operation!.id
        submitTask = Task { [weak self] in
            guard let self else { return }
            defer { self.submitting = false; self.submitTask = nil }
            do {
                let response = try await self.send(value, operationID)
                guard response.ok, !response.requestId.isEmpty else { throw CoreError.badOutput("新评审未确认排队成功") }
                self.submitted = true
                self.awaitingReceipt = false
                self.isStale = false
                self.feedback = "补充证据已保存，新一轮评审已排队"
                await self.didSubmit()
            } catch {
                self.awaitingReceipt = self.unknownResult(error, wasAwaiting: self.awaitingReceipt)
                self.record(error)
                if self.awaitingReceipt { self.feedback = "提交结果待确认，请重试确认；材料已锁定，避免重复发起评审。" }
            }
        }
    }

    /// App 的既有退出保存入口会等待在途操作或恢复回执，失败时保持 App 打开。
    func confirmReceipt() async -> Bool {
        if let pending = prepareTask { _ = await pending.value }
        if awaitingPreparationReceipt { return await prepareRepair() }
        if let pending = submitTask { await pending.value }
        if awaitingReceipt {
            submit()
            if let pending = submitTask { await pending.value }
        }
        return !awaitingReceipt && !awaitingPreparationReceipt
    }

    func reload() async { await refresh() }

    private func unknownResult(_ failure: Error, wasAwaiting: Bool) -> Bool {
        if failure is ReviewResolutionError { return wasAwaiting }
        guard let core = failure as? CoreError else { return true }
        switch core {
        case .timedOut, .badOutput, .launchFailed: return true
        case .coreMissing: return wasAwaiting
        case .exited(_, _, let code):
            return code?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        }
    }

    private func record(_ failure: Error) {
        if case CoreError.exited(_, _, let code) = failure, code == "conflict" || code == "not_found" {
            isStale = true
        }
        error = failure.coreMessage
        feedback = nil
    }
}
// END REVIEW RESOLUTION STORE

// BEGIN VERIFICATION CHECK STORE
@MainActor
final class VerificationCheckStore: ObservableObject {
    let executionRunID: String
    let planSHA: String
    @Published private(set) var running = false
    @Published private(set) var awaitingReceipt = false
    @Published private(set) var succeeded = false
    @Published private(set) var recoveryPending = false
    @Published private(set) var isStale = false
    @Published private(set) var checks: [VerificationCheckResult] = []
    @Published private(set) var error: String?
    @Published private(set) var feedback: String?
    private var operationID: String?
    private var framedRunRejection: String?
    private var operationTask: Task<Void, Never>?
    private let run: (String) async throws -> RunVerificationChecksResponse
    private let status: (String) async throws -> VerificationCheckStatusResponse
    private let didFinish: (Bool) async -> Void

    init(executionRunID: String, planSHA: String, restored: VerificationCheckOperation? = nil,
         run: @escaping (String) async throws -> RunVerificationChecksResponse,
         status: @escaping (String) async throws -> VerificationCheckStatusResponse,
         didFinish: @escaping (Bool) async -> Void) {
        self.executionRunID = executionRunID
        self.planSHA = planSHA
        self.run = run
        self.status = status
        self.didFinish = didFinish
        if let restored, restored.executionRunId == executionRunID, restored.planSha256 == planSHA {
            operationID = restored.operationId
            checks = restored.checks ?? []
            if restored.state == "completed" && restored.verificationOk == true && restored.recoveryPending == true {
                recoveryPending = true
                feedback = "检查已通过，恢复推进待确认。"
            } else if restored.state == "running" || (restored.state == "completed" && restored.verificationOk == true) {
                awaitingReceipt = true
                feedback = "已有验证运行记录。请确认原操作结果，不会重复启动检查。"
            } else {
                error = restored.detail
                feedback = "原验证检查未通过或已中断，可查看结果后重新运行。"
            }
        }
    }

    var hasPendingOperation: Bool { running || awaitingReceipt || recoveryPending }
    var canRun: Bool { !running && !succeeded && (awaitingReceipt || recoveryPending || !isStale) }
    var buttonTitle: String {
        running ? "验证检查处理中…" : awaitingReceipt ? "确认验证检查结果" : recoveryPending ? "继续恢复推进" : "重新运行验证检查"
    }

    func observe(executionRunID: String?, planSHA: String?, allowed: Bool) {
        guard !hasPendingOperation && !succeeded else { return }
        if executionRunID != self.executionRunID || planSHA != self.planSHA || !allowed {
            isStale = true
            error = "执行轮次或计划已变化，请刷新任务后运行当前计划的检查。"
        }
    }

    func start() {
        guard canRun else { return }
        let recovering = awaitingReceipt
        if !recovering && !recoveryPending {
            operationID = UUID().uuidString
            framedRunRejection = nil
            checks = []
        }
        guard let operationID else { return }
        running = true
        error = nil
        feedback = recovering ? "正在确认原验证运行结果，不会重复启动检查。"
            : recoveryPending ? "检查已通过，正在恢复推进；不会重复运行检查。"
            : "正在原任务工作树逐条运行原计划检查，分别记录退出码。"
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.operationTask = nil }
            var attemptedRun = false
            do {
                if recovering {
                    let receipt = try await self.status(operationID)
                    guard receipt.ok else { throw CoreError.badOutput("验证检查状态未确认") }
                    switch receipt.state {
                    case "running":
                        self.awaitingReceipt = true
                        self.checks = receipt.checks ?? self.checks
                        self.feedback = "原验证检查仍在运行。稍后确认结果；不会重复启动检查。"
                        return
                    case "completed":
                        guard let passed = receipt.verificationOk else { throw CoreError.badOutput("验证检查回执缺少结果") }
                        await self.finish(passed: passed, checks: receipt.checks ?? [], detail: receipt.detail,
                                          recoveryPending: receipt.recoveryPending == true)
                        return
                    case "interrupted":
                        await self.finish(passed: false, checks: receipt.checks ?? [],
                            detail: receipt.detail ?? "验证检查已中断，可重新运行检查。")
                        return
                    case "not_found":
                        if let rejection = self.framedRunRejection {
                            // A framed failure can occur after a receipt commit. Only a
                            // confirmed absent intent makes the rejection definitive.
                            self.awaitingReceipt = false
                            self.recoveryPending = false
                            self.error = rejection
                            self.feedback = "核心已确认本次检查未开始；请查看错误并刷新任务状态。"
                            return
                        }
                        break // Unframed lost reply: retain the original intent id.
                    default: throw CoreError.badOutput("未知验证检查状态：\(receipt.state)")
                    }
                }
                attemptedRun = true
                let response = try await self.run(operationID)
                guard response.ok else { throw CoreError.badOutput("验证运行未确认完成") }
                await self.finish(passed: response.verificationOk, checks: response.checks ?? [], detail: response.detail,
                                  recoveryPending: response.recoveryPending == true)
            } catch {
                if attemptedRun, case CoreError.exited(_, _, let code) = error,
                   code?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    self.framedRunRejection = error.coreMessage
                }
                let uncertain: Bool
                switch error as? CoreError {
                case .some(.coreMissing): uncertain = recovering || self.recoveryPending
                default: uncertain = !(error is ReviewResolutionError) || recovering || self.recoveryPending
                }
                self.awaitingReceipt = uncertain
                self.error = error.coreMessage
                self.feedback = uncertain ? "验证运行结果待确认。请确认原操作回执，避免重复执行检查。" : nil
            }
        }
    }

    private func finish(passed: Bool, checks: [VerificationCheckResult], detail: String?, recoveryPending: Bool = false) async {
        self.checks = checks
        awaitingReceipt = false
        self.recoveryPending = passed && recoveryPending
        succeeded = passed && !recoveryPending
        feedback = self.recoveryPending ? "检查已通过，恢复推进待确认。"
            : passed ? "验证检查已通过，继续推进。" : "验证检查未通过；未作人工接受，也未进入评审。"
        error = self.recoveryPending ? detail : passed ? nil : detail ?? "请查看下方独立检查结果。"
        if !self.recoveryPending { await didFinish(passed) }
    }

    func confirmReceipt() async -> Bool {
        if let pending = operationTask { await pending.value }
        if awaitingReceipt || recoveryPending {
            start()
            if let pending = operationTask { await pending.value }
        }
        return !hasPendingOperation
    }
}
// END VERIFICATION CHECK STORE

extension Error {
    /// 核心返回的 error 原文优先，其次本地错误描述。
    var coreMessage: String {
        if let core = self as? CoreError { return core.errorDescription ?? "未知错误" }
        return localizedDescription
    }
}

// BEGIN EXECUTION ANSWER STORE
/// Core owns delivery and history. This store only retains unsaved form edits and in-flight identity.
@MainActor
final class ExecutionAnswerStore: ObservableObject {
    let taskID: String
    private let identity: [String]
    @Published private(set) var question: ExecutionQuestion
    @Published private(set) var answers: [ExecutionAnswer]
    @Published private(set) var customQuestionIDs: Set<String> = []
    @Published private(set) var working = false
    @Published private(set) var saving = false
    @Published private(set) var submitting = false
    @Published private(set) var error: String?
    @Published private(set) var feedback: String?
    @Published private(set) var possiblyStale = false
    @Published private(set) var obsolete = false
    @Published private(set) var resultUnknown = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var readOnly: Bool
    private var revision = 0
    private var savedRevision = 0
    private(set) var generation = 0
    private var operation: (id: String, answers: [ExecutionAnswer], skipAll: Bool)?
    private var stopOperationID: String?
    @Published private(set) var stopResultUnknown = false
    @Published private(set) var stopRequested = false
    private let command: (String, [String: Any]) async throws -> ExecutionQuestionCommandResponse
    private let reconnect: () async throws -> Void
    private let refresh: () async throws -> ExecutionQuestion?

    init(taskID: String, question: ExecutionQuestion, readOnly: Bool = false,
         command: @escaping (String, [String: Any]) async throws -> ExecutionQuestionCommandResponse,
         reconnect: @escaping () async throws -> Void,
         refresh: @escaping () async throws -> ExecutionQuestion?) {
        self.taskID = taskID
        self.question = question
        identity = question.identity
        let restored = Self.restoredAnswers(question)
        answers = restored
        customQuestionIDs = Set(restored.filter { !$0.text.isEmpty }.map(\.questionId))
        self.readOnly = readOnly
        self.command = command
        self.reconnect = reconnect
        self.refresh = refresh
    }

    private static func restoredAnswers(_ question: ExecutionQuestion) -> [ExecutionAnswer] {
        let frozen = question.delivery == "unknown" || question.delivery == "submitting" || question.state == "answered"
        let draft = frozen ? (question.submitted?.answers ?? question.draft) : question.draft
        return question.questions.map { item in
            draft.first { $0.questionId == item.id }
                ?? ExecutionAnswer(questionId: item.id, optionIds: [], text: "", skipped: false)
        }
    }

    var formIdentity: [String] { [taskID] + identity }
    var dirty: Bool { revision != savedRevision }
    var canDiscardUnsaved: Bool {
        dirty && !working && (obsolete || possiblyStale || question.state != "open" || readOnly)
            && (obsolete || (!unknown && question.delivery != "submitting"))
    }
    func discardUnsavedEdits() {
        guard canDiscardUnsaved else { return }
        answers = Self.restoredAnswers(question)
        customQuestionIDs = Set(answers.filter { !$0.text.isEmpty }.map(\.questionId))
        savedRevision = revision
        generation += 1
        feedback = "已放弃未保存的本机编辑，核心历史仍保留"
    }
    var unknown: Bool { resultUnknown || question.delivery == "unknown" }
    var waitingForCodex: Bool { question.source == "codex" && question.state == "open" && question.delivery == "accepted" }
    var inputsLocked: Bool {
        readOnly || obsolete || possiblyStale || working || question.state != "open"
            || !question.answerable || question.delivery == "submitting" || waitingForCodex || unknown || stopResultUnknown || stopRequested
    }
    var canSubmit: Bool {
        !inputsLocked && !question.questions.isEmpty && question.questions.allSatisfy { isAnswered($0.id) }
    }
    func canConfirmSkip(taskID: String, current: ExecutionQuestion?) -> Bool {
        self.taskID == taskID && current?.identity == identity && current?.state == "open"
            && current?.answerable == true && !inputsLocked
    }
    /// 已选择、已填写自定义文字或明确跳过的题数；底栏进度与「还差第 N 题」共用这一口径。
    var answeredCount: Int { question.questions.filter { isAnswered($0.id) }.count }
    /// 底栏提交禁用的原因；可提交时为 nil。
    var submitBlockedReason: String? {
        if canSubmit { return nil }
        if inputsLocked { return working ? "正在处理，请稍候" : statusText }
        if question.questions.isEmpty { return "没有可回答的题目" }
        guard let index = question.questions.firstIndex(where: { !isAnswered($0.id) }) else { return nil }
        return "还差第 \(index + 1) 题"
    }
    private func isAnswered(_ id: String) -> Bool {
        guard let answer = answer(id) else { return false }
        return answer.skipped || !answer.optionIds.isEmpty || !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canRetry: Bool {
        unknown && !working && !obsolete && !possiblyStale && !readOnly && !stopResultUnknown
            && !stopRequested && question.answerable && question.state == "open" && question.source != "codex"
    }
    var interruptedAnswerNotice: String? {
        guard question.isAppInterrupted, question.submitted != nil else { return nil }
        let delivery = question.delivery == "not_applied" ? "答案未被执行端接收" : "答案未确认送达"
        return "原轮次已结束，\(delivery)。原答案已保留，可展开查看并复制。"
    }
    var canStop: Bool {
        !question.isReleaseVerification && !working && !obsolete && !possiblyStale && !readOnly
            && !stopResultUnknown && !stopRequested && question.state == "open"
    }
    var statusText: String {
        if obsolete || possiblyStale { return "可能已过期，草稿已保留" }
        if question.isAppInterrupted { return "执行已中断，原问题与草稿保留" }
        if question.state == "expired" { return "已过期，原问题与草稿保留" }
        if question.state == "stopped" { return "本轮已停止，原问题与草稿保留" }
        if question.state == "answered" {
            if question.terminationReason == "app_closed" { return "答案已接收，执行已中断" }
            switch question.answeredBy {
            case "plus": return "已在 Plus 回答"
            case "kaneopilot": return "已回答，继续执行"
            default: return "问题已回答，回答来源未知"
            }
        }
        if stopResultUnknown { return "停止结果未知，请重新核对；不会自动重发停止请求" }
        if stopRequested { return "停止请求已提交，等待本轮终态" }
        if submitting || question.delivery == "submitting" { return "正在提交答案" }
        if unknown { return "送达结果未知，正在核对" }
        if waitingForCodex { return "答案已提交，等待执行端接收" }
        if !question.answerable { return "请在 Plus 中回答" }
        if question.delivery == "not_applied" { return "原提交明确未应用，可重新提交" }
        return "等待回答"
    }

    func answer(_ id: String) -> ExecutionAnswer? { answers.first { $0.questionId == id } }

    func toggleOption(_ id: String, questionID: String) {
        guard !inputsLocked, let item = question.questions.first(where: { $0.id == questionID }),
              item.options.contains(where: { $0.id == id }), var answer = answer(questionID) else { return }
        answer.skipped = false
        if item.multiSelect {
            let selected = Set(answer.optionIds).symmetricDifference([id])
            answer.optionIds = item.options.filter { selected.contains($0.id) }.map(\.id)
        } else {
            answer.optionIds = [id]
            answer.text = ""
            customQuestionIDs.remove(questionID)
        }
        update(answer)
    }

    func selectCustom(questionID: String) {
        guard !inputsLocked, let item = question.questions.first(where: { $0.id == questionID }),
              item.allowCustom, var answer = answer(questionID) else { return }
        if item.multiSelect && customQuestionIDs.contains(questionID) {
            customQuestionIDs.remove(questionID)
            answer.text = ""
        } else {
            customQuestionIDs.insert(questionID)
            if !item.multiSelect { answer.optionIds = [] }
        }
        answer.skipped = false
        update(answer)
    }

    func setText(_ text: String, questionID: String) {
        guard !inputsLocked, let item = question.questions.first(where: { $0.id == questionID }),
              item.allowCustom, var answer = answer(questionID) else { return }
        answer.text = text
        customQuestionIDs.insert(questionID)
        answer.skipped = false
        if !item.multiSelect { answer.optionIds = [] }
        update(answer)
    }

    func setSkipped(_ skipped: Bool, questionID: String) {
        guard !inputsLocked, var answer = answer(questionID) else { return }
        answer.skipped = skipped
        if skipped { answer.optionIds = []; answer.text = ""; customQuestionIDs.remove(questionID) }
        update(answer)
    }

    private func update(_ value: ExecutionAnswer) {
        guard let index = answers.firstIndex(where: { $0.questionId == value.questionId }), answers[index] != value else { return }
        answers[index] = value
        revision += 1
        generation += 1
        error = nil
        feedback = nil
    }

    func beginObservation() -> Int {
        generation += 1
        return generation
    }

    func observe(current: ExecutionQuestion?, currentRunID: String?, readOnly: Bool, expectedGeneration: Int? = nil) {
        guard expectedGeneration == nil || expectedGeneration == generation else { return }
        self.readOnly = readOnly
        guard currentRunID == identity[0], let current, current.identity == identity else {
            obsolete = true
            return
        }
        // Core state may advance while a local command/read is in flight. Keep the
        // controls locked, but do not leave the retained card on an older state.
        apply(current)
        possiblyStale = false
    }

    private func apply(_ current: ExecutionQuestion) {
        guard current.identity == identity else { obsolete = true; return }
        if question.terminationReason == "app_closed", current.terminationReason != "app_closed" { return }
        // A verified App shutdown may correct an older expired classification.
        // Older replies still cannot reopen a closed question or undo that correction.
        let interruptionCorrection = question.state == "expired" && current.terminationReason == "app_closed"
            && ["stopped", "answered"].contains(current.state)
        if ["answered", "expired", "stopped"].contains(question.state),
           current.state != question.state, !interruptionCorrection { return }
        generation += 1
        question = current
        // The send owns its exact answer snapshot until it finishes; a concurrent
        // observer must not replace it with a pre-submit draft.
        if !submitting && (current.delivery == "unknown" || current.delivery == "submitting" || !dirty) {
            answers = Self.restoredAnswers(current)
            customQuestionIDs = Set(answers.filter { !$0.text.isEmpty }.map(\.questionId))
            savedRevision = revision
        }
        if current.delivery != "none" { resultUnknown = current.delivery == "unknown" }
        if current.state != "open" { stopResultUnknown = false }
    }

    func loadingFailed(_ failure: Error) {
        possiblyStale = true
        error = failure.coreMessage
    }

    private var payload: [String: Any] {
        var body: [String: Any] = ["task_id": taskID, "request_id": question.requestId,
                                   "questions_sha256": question.questionsSha256]
        if let verificationID = question.verificationId {
            body["verification_id"] = verificationID
            body["expected_context_sha256"] = question.contextSha256
        } else { body["run_id"] = question.runId }
        return body
    }

    private func commandName(_ operation: String) -> String {
        if question.isReleaseVerification {
            return "\(operation)-release-verification-answers"
        }
        return operation == "reconcile" ? "reconcile-execution-question" : "\(operation)-execution-answers"
    }

    @discardableResult
    private func accept(_ response: ExecutionQuestionCommandResponse) -> Bool {
        guard response.taskId == taskID, response.runId == identity[0] else {
            possiblyStale = true
            error = "返回的问题身份不匹配，草稿已保留"
            return false
        }
        if question.isReleaseVerification,
           response.verificationId != question.verificationId || response.contextSha256 != question.contextSha256 {
            possiblyStale = true
            error = "返回的补验证身份不匹配，草稿已保留"
            return false
        }
        guard let current = question.isReleaseVerification
            ? response.releaseVerificationQuestion : response.executionQuestion else { obsolete = true; return false }
        apply(current)
        return !obsolete
    }

    private func finishWorking() {
        working = false
        let pending = idleWaiters
        idleWaiters = []
        pending.forEach { $0.resume() }
    }

    func finishForExit() async -> Bool {
        while working { await withCheckedContinuation { idleWaiters.append($0) } }
        guard dirty else { return true }
        guard !inputsLocked else {
            if error == nil { error = "这份草稿尚未保存，请先核对当前问题再退出" }
            return false
        }
        return await saveNow()
    }

    @discardableResult
    func saveNow() async -> Bool {
        guard dirty else { return true }
        guard !inputsLocked else { return false }
        working = true; saving = true; generation += 1
        defer { saving = false; finishWorking() }
        let value = answers
        let saved = revision
        do {
            var body = payload
            // Save is local only; protocol does not accept run_id on this command.
            body.removeValue(forKey: "run_id")
            body["answers"] = value.map(\.payload)
            accept(try await command(commandName("save"), body))
            guard !obsolete, !possiblyStale else { return false }
            savedRevision = saved
            feedback = "草稿已保存"
            error = nil
            return true
        } catch {
            record(error)
            return false
        }
    }

    func submit(skipAll: Bool = false, retry: Bool = false) async {
        guard retry ? canRetry : (skipAll ? !inputsLocked : canSubmit) else { return }
        let frozen: [ExecutionAnswer]
        if retry {
            frozen = operation?.answers ?? question.submitted?.answers ?? answers
        } else if skipAll {
            frozen = question.questions.map { ExecutionAnswer(questionId: $0.id, optionIds: [], text: "", skipped: true) }
        } else { frozen = answers }
        // Only an explicit same-answer retry creates a new operation after unknown.
        operation = (UUID().uuidString, frozen, skipAll && !retry)
        answers = frozen
        working = true; submitting = true; generation += 1
        error = nil; feedback = nil
        var body = payload
        body["operation_id"] = operation!.id
        if skipAll && !retry { body["skip_all"] = true } else { body["answers"] = frozen.map(\.payload) }
        do {
            if accept(try await command(commandName("submit"), body)) {
                savedRevision = revision
            } else { resultUnknown = true }
        } catch {
            if Self.uncertain(error) { resultUnknown = true }
            record(error)
        }
        submitting = false; finishWorking()
        // Exactly one read-only reconciliation; no implicit resend, including on close/quit.
        if unknown { await reconcile() }
        else { await reload() }
    }

    func reconcile() async {
        guard !working, !obsolete, !readOnly else { return }
        working = true; generation += 1
        defer { finishWorking() }
        do {
            let body = question.isReleaseVerification ? payload : ["task_id": taskID, "run_id": question.runId]
            if accept(try await command(commandName("reconcile"), body)) {
                possiblyStale = false
                error = nil
            }
        } catch { self.error = error.coreMessage }
    }

    func reload() async {
        guard !working else { return }
        working = true; generation += 1
        let refreshGeneration = generation
        defer { finishWorking() }
        do {
            let current = try await refresh()
            // refresh can itself publish observations before returning its earlier
            // DTO. Only use the direct reply when no newer observation began.
            guard generation == refreshGeneration else { return }
            if let current, current.identity == identity { apply(current); possiblyStale = false; error = nil }
            else { obsolete = true }
        } catch {
            guard generation == refreshGeneration else { return }
            loadingFailed(error)
        }
    }

    func reconnectObserver() async {
        guard !working, !obsolete, !readOnly, question.state == "open" else { return }
        working = true; generation += 1
        do { try await reconnect(); error = nil }
        catch { self.error = error.coreMessage }
        finishWorking()
        await reload()
    }

    func stop() async {
        guard canStop else { return }
        working = true; generation += 1
        stopOperationID = UUID().uuidString
        do {
            let response = try await command("stop-execution", ["task_id": taskID, "run_id": identity[0], "operation_id": stopOperationID!])
            accept(response)
            stopResultUnknown = response.status == "unknown"
            stopRequested = !stopResultUnknown
            feedback = stopResultUnknown ? nil : "停止请求已提交，等待本轮终态"
            error = nil
        } catch {
            if Self.uncertain(error) { stopResultUnknown = true }
            record(error)
        }
        finishWorking()
        if stopResultUnknown { await reconcile() } else { await reload() }
    }

    private func record(_ failure: Error) {
        error = failure.coreMessage
        if case CoreError.exited(_, _, let code) = failure, ["conflict", "stale_run", "not_found"].contains(code ?? "") {
            possiblyStale = true
        }
    }

    private static func uncertain(_ failure: Error) -> Bool {
        switch failure {
        case CoreError.timedOut, CoreError.badOutput: return true
        case CoreError.exited(_, _, let code): return code == nil
        default: return false
        }
    }
}
// END EXECUTION ANSWER STORE
