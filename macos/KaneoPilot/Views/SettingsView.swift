import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 设置的四页（KP-UI03，ui-spec §4.9）：运行端 / 项目 / 连接 / 高级，默认落在「运行端」。
/// 角色编辑器与确认弹窗保留，规划 / 执行 / 评审改为运行端页上的摘要行加编辑面板。
enum SettingsSegment: String, CaseIterable, Identifiable {
    case roles, projects, connections, advanced
    var id: String { rawValue }
    var title: String {
        switch self {
        case .roles: return "运行端"
        case .projects: return "项目"
        case .connections: return "连接"
        case .advanced: return "高级"
        }
    }
    // Existing contextual entry points route to the new containing page.
    static var planner: Self { .roles }
    static var review: Self { .roles }
    static var exec: Self { .roles }
    static var general: Self { .advanced }
}

/// 运行端页的面板：规划 / 执行 / 评审三个编辑面板与 Desktop 管理面板（同一时刻最多一个）。
private enum RoleSheet: String, Identifiable {
    case planner, exec, review, desktop
    var id: String { rawValue }
}

private struct DesktopAutomationScheduleDraft {
    let sourceID: String?
    let sourceRrule: String?
    var kind: String
    var minutesText: String
    var hour: Int
    var minute: Int

    init(_ status: DesktopAutomationStatusResponse.RoleStatus,
         schedule: DesktopAutomationStatusResponse.Schedule) {
        sourceID = status.automationId
        sourceRrule = status.rrule
        kind = schedule.kind
        minutesText = schedule.minutes.map(String.init) ?? "60"
        hour = schedule.hour ?? 0
        minute = schedule.minute ?? 0
    }

    var schedule: DesktopAutomationStatusResponse.Schedule {
        DesktopAutomationStatusResponse.Schedule(
            kind: kind, minutes: kind == "interval" ? Int(minutesText) : nil,
            hour: kind == "daily" ? hour : nil, minute: kind == "daily" ? minute : nil)
    }
}

private struct DesktopAutomationScheduleEditor: View {
    @EnvironmentObject private var model: AppViewModel
    let role: DesktopAutomationRole
    let status: DesktopAutomationStatusResponse.RoleStatus?
    @Binding var draft: DesktopAutomationScheduleDraft?

    private var editable: Bool {
        model.desktopAutomationStatus?.supported == true
            && status?.controllable == true && status?.scheduleEditable == true
            && status?.schedule?.payload != nil && status?.rrule != nil
            && ["ACTIVE", "PAUSED"].contains(status?.status ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let status {
                SettingsFieldRow("当前运行安排", status.scheduleSummary)
                if !status.timeZone.isEmpty {
                    Text("本机时区：\(status.timeZone)")
                        .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                }
            }
            if editable, draft != nil {
                Picker("运行安排", selection: Binding(
                    get: { draft?.kind ?? "" }, set: { draft?.kind = $0 })) {
                        Text("每隔 N 分钟").tag("interval")
                        Text("每天固定时间").tag("daily")
                    }
                    .font(.kpBody)
                if draft?.kind == "interval" {
                    HStack(spacing: Spacing.s) {
                        Text("每隔").font(.kpBody)
                        TextField("1–1440", text: Binding(
                            get: { draft?.minutesText ?? "" }, set: { draft?.minutesText = $0 }))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder).frame(width: 80)
                            .accessibilityLabel("\(role == .plan ? "规划" : "Review") 间隔分钟")
                        Text("分钟（1–1440）").font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    }
                } else if draft?.kind == "daily" {
                    HStack(spacing: Spacing.s) {
                        Text("每天").font(.kpBody)
                        Picker("小时", selection: Binding(
                            get: { draft?.hour ?? 0 }, set: { draft?.hour = $0 })) {
                                ForEach(0..<24) { Text(String(format: "%02d", $0)).tag($0) }
                            }
                            .frame(width: 100)
                        Picker("分钟", selection: Binding(
                            get: { draft?.minute ?? 0 }, set: { draft?.minute = $0 })) {
                                ForEach(0..<60) { Text(String(format: "%02d", $0)).tag($0) }
                            }
                            .frame(width: 100)
                    }
                }
                Button("保存运行时间") {
                    guard let schedule = draft?.schedule else { return }
                    Task { await model.setDesktopAutomationSchedule(role, schedule: schedule) }
                }
                .disabled(model.desktopAutomationInFlight || draft?.schedule.payload == nil
                          || draft?.schedule == status?.schedule)
                .accessibilityLabel("保存\(role == .plan ? "规划" : " Review")运行时间")
                Text("仅保存运行时间，不会开启已关闭的任务。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                if draft?.schedule.payload == nil {
                    SettingsNotice(text: "间隔须为 1 到 1440 分钟。", icon: "exclamationmark.circle.fill", tone: Color.kpRed)
                }
            } else if let status, status.controllable && !status.scheduleEditable {
                Text("当前运行安排只读，请在 Codex 中修改。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            }
            if status?.nativeAutomationURL != nil {
                Button("在 Codex 中提前执行") { model.openDesktopAutomation(role) }
                    .font(.kpBody)
                    .accessibilityLabel(role == .plan ? "在 Codex 中提前执行规划" : "在 Codex 中提前执行 Review")
                Text("打开任务后点击“立即执行”。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            }
        }
        .disabled(model.desktopAutomationInFlight)
        .onAppear { seedDraftIfNeeded() }
        .onChange(of: status?.rrule) { _, _ in seedDraftIfNeeded() }
        .onChange(of: status?.automationId) { _, _ in seedDraftIfNeeded() }
        .onChange(of: editable) { _, _ in seedDraftIfNeeded() }
    }

    private func seedDraftIfNeeded() {
        guard let status else { return }
        guard editable, let schedule = status.schedule else {
            if let rrule = status.rrule, draft?.sourceRrule != rrule { draft = nil }
            return
        }
        guard draft == nil || draft?.sourceID != status.automationId
                || draft?.sourceRrule != status.rrule else { return }
        draft = DesktopAutomationScheduleDraft(status, schedule: schedule)
    }
}

/// 设置（§4.4 / v3 §4.9）：顶部分段 运行端 / 项目 / 连接 / 高级。
struct SettingsView: View {
    @EnvironmentObject private var model: AppViewModel

    var initialSegment: SettingsSegment = .roles

    @ObservedObject private var mcpManager = MCPServiceManager.shared

    @State private var segment: SettingsSegment = .roles
    /// 当前打开的编辑 / 管理面板；打开、取消、保存成功经 openRoleSheet / cancelRoleSheet / closeRoleSheet。
    @State private var activeSheet: RoleSheet?
    @State private var desktopPlanScheduleDraft: DesktopAutomationScheduleDraft?
    @State private var desktopReviewScheduleDraft: DesktopAutomationScheduleDraft?

    // MARK: PI 执行配置状态（§4.4 / protocol §5.17 + v3 §5.23.3）
    @State private var execConfig: ExecConfig?
    @State private var execDefaults: ExecConfig?
    @State private var execCaps: ExecCapabilitiesResponse?
    @State private var execLoaded = false
    @State private var execLoading = false
    @State private var execError: String?
    @State private var savingExec = false
    /// 保存失败的核心原文（执行面板脚栏上方；草稿保留）。
    @State private var execSaveError: String?
    /// 防止初次读取或重试的旧响应再次播种草稿；检测只更新能力快照。
    @State private var execLoadGeneration = 0
    @State private var execDraftSeeded = false
    @State private var selProvider = ""
    @State private var selModel = ""
    @State private var selEffort = ""
    @State private var selPreset = ""
    // v3 §5.23.3：任务执行后端（codex|pi_desktop）与 pi_desktop 分支草稿。
    // 2026-11-22：pi 执行不再支持——旧值回落 Pi-Desktop-Plus 并提示。
    @State private var selBackend = "pi_desktop"
    @State private var execLegacyBackend: String?
    @State private var execCodexModel = ""
    @State private var execCodexEffort = ""
    @State private var execCodexSandbox = "workspace-write"
    @State private var pdModelSource = "custom"
    @State private var pdAdvancedExpanded = false
    @State private var pdConnectionFile = ""
    @State private var pdProviderId = ""
    @State private var pdModelId = ""
    @State private var pdThinkingLevel = ""
    /// permission_mode 必须用户显式保存：草稿空 = 未选择（不自动补 auto）。
    @State private var pdPermissionMode = ""
    // §5.27：一次性 AI 处理的模型覆盖（合并冲突 / 构建失败 / 检查失败共用）。
    @State private var pdOneShotEnabled = false
    @State private var pdOneShotExpanded = false
    @State private var pdOneShotModelId = ""
    @State private var pdOneShotThinking = ""
    @State private var piDesktopCatalog: PiDesktopCatalogResponse?
    @State private var piDesktopCatalogLoading = false
    @State private var piDesktopCatalogError: String?
    @State private var piDesktopCatalogNotice: String?
    @State private var piDesktopCatalogGeneration = 0
    @State private var piDesktopCatalogRevision = 0
    @State private var providerSearchText = ""
    @State private var modelSearchText = ""
    @State private var modelPopoverPresented = false
    @State private var settingDefaultConnectionFile = false
    @State private var piDesktopProbeLoading = false
    @State private var piDesktopProbeControlText: String?

    private static let piDesktopThinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    // MARK: Codex 规划配置状态（§4.4 / protocol §5.22.6 + v3 §5.23.2）
    @State private var plannerLoaded = false
    @State private var stdModel = ""
    @State private var stdEffort = ""
    @State private var fixModel = ""
    @State private var fixEffort = ""
    /// v3 §5.23.2：默认规划方式预选（builtin|spec_plan）。
    @State private var selDefaultMethod = "builtin"
    /// 保存失败红字（核心 error 原文；草稿保留）。
    @State private var plannerSaveError: String?

    // MARK: Review 环境状态（v3 §5.23.4）
    @State private var reviewConfig: ReviewConfig?
    @State private var reviewDefaults: ReviewConfig?
    @State private var reviewLoaded = false
    @State private var reviewLoading = false
    @State private var reviewError: String?
    @State private var reviewSaving = false
    @State private var reviewSaveError: String?
    @State private var selReviewMode = "inherit"
    @State private var selReviewProvider = ""
    @State private var selReviewModel = ""
    @State private var selReviewEffort = ""

    // MARK: v4 §5.24.1 角色运行端选择（各自独立，互不联动）
    /// 规划运行端（codex|pi_desktop；缺省 codex）。
    @State private var plannerBackend = "codex"
    /// Plus 规划五字段草稿（permission_mode 固定 auto，不提供选择）。
    @State private var plModelSource = "custom"
    @State private var plConnectionFile = ""
    @State private var plProviderId = ""
    @State private var plModelId = ""
    @State private var plThinkingLevel = ""
    /// Review 运行端（pi|pi_desktop；缺省 pi）与 Plus 五字段草稿。
    @State private var reviewBackend = "pi"
    @State private var rvModelSource = "custom"
    @State private var rvConnectionFile = ""
    @State private var rvProviderId = ""
    @State private var rvModelId = ""
    @State private var rvThinkingLevel = ""


    // MARK: 执行端调度状态（§5.19，v1.6）
    @AppStorage("executorSchedulingEnabled") private var executorEnabled = true
    @State private var executorStatus: ExecutorStatusResponse?
    @State private var maxActiveTasks = 2
    /// 全局在途上限：步进后 0.6 秒内无新操作才提交；失败退回这里记着的服务端值（KP-UI03）。
    @State private var savedMaxActiveTasks = 2
    @State private var maxActiveCommitTask: Task<Void, Never>?
    @State private var maxActiveGeneration = 0
    @State private var maxActiveError: String?
    @State private var backgroundSeeded = false
    /// kp-rt01：评审单轮上限（分钟）；saved == nil 表示跟随执行端上限。
    @State private var reviewTimeoutMinutes = 30
    @State private var savedReviewTimeoutMinutes: Int?
    @State private var reviewTimeoutCommitTask: Task<Void, Never>?
    @State private var reviewTimeoutGeneration = 0
    @State private var reviewTimeoutError: String?
    @State private var reviewTimeoutSeeded = false
    @State private var intakeDetailOpen = false
    @State private var execChecksOpen = false
    @State private var execChecksAutoOpened = false
    @State private var plannerDetailOpen = false
    @State private var plannerDetailAutoOpened = false
    @State private var plannerClaudeModel = "sonnet"
    @State private var plannerClaudeEffort = "high"
    @State private var reviewClaudeModel = "sonnet"
    @State private var reviewClaudeEffort = "high"

    // MARK: §5.33 Magpie 接管（2026-11-22）
    /// 已保存但暂不启用的运行端（claude/qoder）：面板提示，保存后切回默认。
    @State private var plannerLegacyBackend: String?
    @State private var reviewLegacyBackend: String?
    @State private var reviewCodexModel = ""
    @State private var reviewCodexEffort = "high"
    @State private var plannerQoderModel = "auto"
    @State private var plannerQoderEffort = "inherit"
    @State private var reviewQoderModel = "auto"
    @State private var reviewQoderEffort = "inherit"
    @State private var reviewGeneration = 0
    @State private var executorGeneration = 0

    // MARK: 工作树（KP-WT01，protocol §5.29.6）
    @State private var worktreeRoot = ""
    @State private var worktreeRetentionDays = 7
    @State private var savedWorktreeRetentionDays = 7
    @State private var worktreeRetentionCommitTask: Task<Void, Never>?
    @State private var worktreeRetentionGeneration = 0
    @State private var worktreeRetentionError: String?
    @State private var worktreeConcurrency = 4
    @State private var savedWorktreeConcurrency = 4
    @State private var worktreeConcurrencyCommitTask: Task<Void, Never>?
    @State private var worktreeConcurrencyGeneration = 0
    @State private var worktreeConcurrencyError: String?
    @State private var worktreeSeeded = false
    @State private var showWorktreeRelocate = false
    @State private var worktreeBackupDir = ""

    var body: some View {
        VStack(spacing: 0) {
            Picker("设置分组", selection: $segment) {
                ForEach(SettingsSegment.allCases) { s in
                    Text(s.title).tag(s)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            .accessibilityLabel("设置分组：\(segment.title)")
            switch segment {
            case .roles:
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Spacing.xl) {
                            rolesSection(compact: viewport.size.width < 650)
                            desktopQueueSection
                        }
                        .padding(.horizontal, Spacing.l)
                        .padding(.top, Spacing.s)
                        .padding(.bottom, Spacing.xl)
                    }
                }
            case .projects:
                ProjectMappingsView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .connections:
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Spacing.xl) {
                            localConnections(wide: viewport.size.width >= 680)
                            MobileConnectionView()
                        }
                        .padding(.horizontal, Spacing.l)
                        .padding(.top, Spacing.s)
                        .padding(.bottom, Spacing.xl)
                    }
                }
            case .advanced:
                advancedPage
            }
        }
        .background(Color.kpControl)
        .onAppear { segment = initialSegment }
        .sheet(item: $activeSheet) { sheet in
            roleSheetContent(sheet)
                .environmentObject(model)
        }
        .task {
            await model.refreshDesktopAutomation()
            if !execLoaded && !execLoading && !savingExec { await loadExecConfig() }
            if !plannerLoaded && !model.plannerLoading { await loadPlanner() }
            if !reviewLoaded && !reviewLoading { await loadReview() }
            if model.desktopQueueStatus == nil { await model.refreshDesktopQueue() }
            if model.reviewCapabilities == nil {
                await model.refreshReviewCapabilities()
            }
        }
        // §4.10：切运行端**只**刷新只读能力/候选，绝不重载配置覆盖草稿。
        .onReceive(AppRuntime.shared.scheduler.$status) { applyExecutorStatus($0) }
        .onAppear { seedReviewTimeout(model.overview?.settings?.reviewTimeoutSeconds) }
        .onChange(of: model.overview?.settings?.reviewTimeoutSeconds) { _, seconds in
            seedReviewTimeout(seconds)
        }
        .onChange(of: plannerBackend) { _, backend in
            guard backend == "pi_desktop" else { return }
            Task { await model.refreshPlannerConfig() }
        }
        .onChange(of: reviewBackend) { _, _ in
            Task { await model.refreshReviewCapabilities() }
        }
        .onChange(of: selBackend) { _, _ in
            invalidatePiDesktopCatalog()
            guard plusBlockInPlay else { return }
            ensurePiDesktopConnectionFile()
            Task { await refreshPiDesktopCatalog() }
        }
        .onChange(of: segment) { _, value in
            invalidatePiDesktopCatalog()
            // 进入运行端页刷新 Desktop 状态；Plus 目录只在执行面板打开时读取（openRoleSheet）。
            if value == .roles {
                Task {
                    await model.refreshDesktopAutomation()
                    await model.refreshDesktopQueue()
                }
            }
        }
        .onChange(of: pdConnectionFile) { _, _ in
            piDesktopProbeControlText = nil
            if settingDefaultConnectionFile {
                settingDefaultConnectionFile = false
            } else {
                invalidatePiDesktopCatalog()
            }
        }
        .onChange(of: [pdModelSource, pdProviderId]) { _, _ in
            invalidatePiDesktopCatalog()
            guard plusBlockInPlay else { return }
            Task { await refreshPiDesktopCatalog() }
        }
        .onChange(of: pdModelId) { _, _ in invalidatePiDesktopCatalog(clear: false) }
        .onChange(of: pdThinkingLevel) { _, _ in invalidatePiDesktopCatalog(clear: false) }
    }

    // MARK: 运行端首页

    private func rolesSection(compact: Bool) -> some View {
        let layout = compact
            ? AnyLayout(VStackLayout(spacing: Spacing.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.m))
        return VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text("角色运行端").font(.kpSection)
                Spacer(minLength: 0)
                Text("更改仅对新请求和新轮次生效。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            }
            layout {
                RoleSummaryCard(compact: compact, role: "规划", systemImage: "list.bullet.clipboard",
                               summary: plannerSummary,
                               readiness: plannerReadiness.text,
                               tone: plannerReadiness.tone,
                               loading: model.plannerLoading,
                               loadError: model.plannerError,
                               retryAccessibilityLabel: "重新读取规划配置",
                               onRetry: { Task { await loadPlanner() } },
                               onEdit: { openRoleSheet(.planner) })
                RoleSummaryCard(compact: compact, role: "执行", systemImage: "play",
                               summary: execSummary,
                               readiness: execReadiness.text,
                               tone: execReadiness.tone,
                               loading: execLoading,
                               loadError: execError,
                               retryAccessibilityLabel: "重试读取执行配置",
                               onRetry: { Task { await loadExecConfig() } },
                               onEdit: { openRoleSheet(.exec) })
                RoleSummaryCard(compact: compact, role: "评审", systemImage: "checkmark.bubble",
                               summary: reviewSummary,
                               readiness: reviewReadiness.text,
                               tone: reviewReadiness.tone,
                               loading: reviewLoading,
                               loadError: reviewError,
                               retryAccessibilityLabel: "重新读取 Review 配置",
                               onRetry: { Task { await loadReview() } },
                               onEdit: { openRoleSheet(.review) })
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 后端就绪的一句话状态：可用绿、必需工具缺失橙、不可用红、未上报灰（圆点加文字，不只靠颜色）。
    private func backendReadiness(_ status: PlusBackendStatus?, name: String) -> (text: String, tone: Color) {
        guard let available = status?.available else { return ("\(name) 就绪态未上报", Color.kpGray) }
        if !available { return ("\(name) 不可用", Color.kpRed) }
        if status?.toolsOk == false { return ("\(name) 必需工具缺失", Color.kpOrange) }
        return ("\(name) 可用", Color.kpGreen)
    }

    private func permissionLabel(_ mode: String) -> String {
        switch mode {
        case "ask": return "询问"
        case "accept-edits": return "接受编辑"
        case "auto": return "自动"
        default: return mode
        }
    }

    /// Plus 五字段的一句话摘要；权限取已保存值，规划与 Review 角色用固定值。
    private func plusSummary(_ config: ExecPiDesktopConfig?, permission: String? = nil,
                             method: String? = nil) -> RoleConfigurationSummary {
        let details: String
        if let config, config.effectiveModelSource == "inherit" {
            details = "跟随 Plus 默认配置"
        } else if let config {
            details = "\(config.providerId ?? "—") / \(config.modelId ?? "—") · \(config.thinkingLevel ?? "—")"
        } else {
            details = "尚未保存"
        }
        let mode = permission ?? config?.permissionMode
        let permissionText = mode.flatMap { $0.isEmpty ? nil : "权限：" + permissionLabel($0) }
        let context = [method, permissionText].compactMap { $0 }.joined(separator: " · ")
        return RoleConfigurationSummary(backend: "Pi-Desktop-Plus", details: details, context: context)
    }

    /// 规划行摘要：运行端 · 模型 · 思考等级（评审修复相同时注明）· 默认规划方式。只读已保存配置。
    private var plannerSummary: RoleConfigurationSummary? {
        guard let saved = model.plannerConfig else { return nil }
        let method = saved.effectiveDefaultMethod == "spec_plan" ? "Spec Planner" : "内置规划"
        switch model.plannerEffectiveBackend {
        case "codex_desktop":
            return RoleConfigurationSummary(backend: "Codex Desktop", details: "继承 Desktop 会话/自动任务", context: method)
        case "claude":
            let claude = saved.config?.claude
            return RoleConfigurationSummary(backend: "Claude", details: "\(claude?.model ?? "sonnet") · \(claude?.effort ?? "high")", context: "内置规划")
        case "qoder":
            let qoder = saved.config?.qoder
            return RoleConfigurationSummary(backend: "Qoder CLI", details: "\(qoder?.model ?? "auto") · \(qoder?.reasoningEffort ?? "inherit")", context: "内置规划")
        case "pi_desktop":
            return plusSummary(model.plannerPlusConfig, permission: ExecPiDesktopConfig.fixedPlanPermission, method: "内置规划")
        default:
            let standard = saved.effective("standard")
            let reviewFix = saved.effective("review_fix")
            let details = "\(standard?.plannerModel ?? "—") · \(standard?.reasoningEffort ?? "—")"
            let fix = standard == reviewFix
                ? "评审修复相同"
                : "评审修复 \(reviewFix?.plannerModel ?? "—") · \(reviewFix?.reasoningEffort ?? "—")"
            return RoleConfigurationSummary(backend: "Codex CLI", details: details, context: method + " · " + fix)
        }
    }

    /// 规划行就绪状态：按已保存的运行端取对应的就绪判断（Codex 看认证，其余看后端就绪态）。
    private var plannerReadiness: (text: String, tone: Color) {
        guard model.plannerConfig != nil else {
            return model.plannerError != nil ? ("读取失败", Color.kpRed) : ("未读取", Color.kpGray)
        }
        let caps = model.plannerCapabilities
        switch model.plannerEffectiveBackend {
        case "codex_desktop":
            return desktopReadiness
        case "claude":
            return backendReadiness(caps?.backends?.claude, name: "Claude")
        case "qoder":
            return backendReadiness(caps?.backends?.qoder, name: "Qoder CLI")
        case "pi_desktop":
            return backendReadiness(caps?.plusBackend, name: "Plus")
        default:
            let ready = caps?.auth?.ready
            if ready == true { return ("已登录", Color.kpGreen) }
            if ready == false { return ("未登录", Color.kpRed) }
            return ("未取得认证状态", Color.kpGray)
        }
    }

    /// 执行行摘要：已保存的任务执行后端 · 模型 · 思考等级（Plus 再加权限）。
    private var execSummary: RoleConfigurationSummary? {
        guard let base = execBase else { return nil }
        switch base.effectiveBackend {
        case "pi_desktop":
            return plusSummary(base.piDesktop)
        case "codex":
            return RoleConfigurationSummary(backend: "Codex CLI", details: "\(base.codex?.model ?? "—") · \(base.codex?.reasoningEffort ?? "—")", context: base.codex?.sandboxLabel ?? ExecCodexConfig.sandboxLabel(for: "workspace-write"))
        default:
            return RoleConfigurationSummary(backend: "Pi CLI", details: "\(base.provider ?? "—") / \(base.model ?? "—")", context: "思考等级 \(base.reasoningEffort ?? "—")")
        }
    }

    /// 执行行就绪状态：按已保存的后端取 exec-capabilities 里对应的一项。
    private var execReadiness: (text: String, tone: Color) {
        guard let base = execBase, let caps = execCaps else {
            return execError != nil ? ("读取失败", Color.kpRed) : ("未读取", Color.kpGray)
        }
        if base.effectiveBackend == "pi_desktop" {
            let available = caps.piDesktop?.available
            if available == true { return ("Plus 可用", Color.kpGreen) }
            if available == false { return ("Plus 不可用", Color.kpRed) }
            return ("Plus 就绪态未知", Color.kpGray)
        }
        if base.effectiveBackend == "codex" {
            let available = caps.codex?.available
            if available == true { return ("Codex CLI 可用", Color.kpGreen) }
            if available == false { return ("Codex CLI 不可用", Color.kpRed) }
            return ("Codex CLI 就绪态未知", Color.kpGray)
        }
        let checks = caps.checks ?? []
        if checks.contains(where: { $0.ok == false }) { return ("PI 环境未通过", Color.kpRed) }
        return checks.isEmpty ? ("PI CLI 就绪态未知", Color.kpGray) : ("PI CLI 可用", Color.kpGreen)
    }

    /// 评审行摘要：已保存的 Review 运行端 · 模型 · 思考等级（Pi CLI 继承时写明）。
    private var reviewSummary: RoleConfigurationSummary? {
        guard let config = reviewConfig ?? reviewDefaults else { return nil }
        switch config.effectiveBackend {
        case "codex_desktop":
            return RoleConfigurationSummary(backend: "Codex Desktop", details: "继承 Desktop 会话/自动任务")
        case "qoder":
            return RoleConfigurationSummary(backend: "Qoder CLI", details: "\(config.qoder?.model ?? "auto") · \(config.qoder?.reasoningEffort ?? "inherit")")
        case "claude":
            return RoleConfigurationSummary(backend: "Claude", details: "\(config.claude?.model ?? "—") · \(config.claude?.effort ?? "—")")
        case "codex":
            return RoleConfigurationSummary(backend: "Codex", details: "\(config.codex?.model ?? config.codex?.plannerModel ?? "—") · \(config.codex?.reasoningEffort ?? "—")")
        case "pi_desktop":
            return plusSummary(config.piDesktop, permission: ExecPiDesktopConfig.fixedReviewPermission)
        default:
            if config.effectiveMode == "custom" {
                return RoleConfigurationSummary(backend: "Pi CLI", details: "\(config.provider ?? "—") / \(config.model ?? "—") · \(config.reasoningEffort ?? "—")")
            }
            return RoleConfigurationSummary(backend: "Pi CLI", details: "继承本机 PI 默认会话配置")
        }
    }

    /// 评审行就绪状态：按已保存的运行端取 review-capabilities 里对应的一项。
    private var reviewReadiness: (text: String, tone: Color) {
        guard let config = reviewConfig ?? reviewDefaults else {
            return reviewError != nil ? ("读取失败", Color.kpRed) : ("未读取", Color.kpGray)
        }
        let caps = model.reviewCapabilities
        switch config.effectiveBackend {
        case "pi_desktop": return backendReadiness(caps?.piDesktop, name: "Plus")
        case "claude": return backendReadiness(caps?.claude, name: "Claude")
        case "codex": return backendReadiness(caps?.codex, name: "Codex")
        case "qoder": return backendReadiness(caps?.qoder, name: "Qoder CLI")
        case "codex_desktop": return desktopReadiness
        default: return backendReadiness(caps?.pi, name: "Pi CLI")
        }
    }

    // MARK: Desktop 自动领取

    private var desktopBindingTitle: String {
        guard let status = model.desktopQueueStatus else { return "尚未读取 Desktop 领取状态" }
        let title = status.autoConfigured ? "已绑定原生自动任务" : "尚未绑定原生自动任务"
        return model.desktopQueueError == nil ? title : "上次读取 · " + title
    }

    private var desktopBindingTone: Color {
        guard model.desktopQueueError == nil, let status = model.desktopQueueStatus else { return Color.kpGray }
        return status.autoConfigured ? Color.kpGreen : Color.kpOrange
    }

    /// 规划 / 评审选 Codex Desktop 时的就绪状态：看原生自动任务是否已绑定。
    private var desktopReadiness: (text: String, tone: Color) {
        (desktopBindingTitle, desktopBindingTone)
    }

    private var desktopQueueSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text("Desktop 自动领取").font(.kpSection)
                Spacer()
                desktopManageAction
            }
            GroupPanel(background: Color.kpWindow.opacity(0.5), border: Color.kpSeparator.opacity(0.6)) {
                HStack(spacing: Spacing.m) {
                    Image(systemName: "desktopcomputer")
                        .font(.kpTitle).foregroundStyle(Color.kpSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text("允许 Desktop 领取").font(.kpBody.weight(.semibold))
                        HStack(spacing: Spacing.xs) {
                            Circle().fill(desktopBindingTone).frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text(desktopBindingTitle).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        }
                    }
                    Spacer()
                    if let queue = model.desktopQueueStatus {
                        Toggle("允许 Desktop 领取", isOn: Binding(
                            get: { queue.enabled },
                            set: { value in Task { await model.setDesktopQueueEnabled(value) } }))
                            .toggleStyle(.switch).labelsHidden()
                            .disabled(model.desktopQueueInFlight)
                    } else {
                        Text(model.desktopQueueInFlight ? "读取中" : "未读取")
                            .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    }
                }
                .padding(Spacing.m)
                ListRule()
                desktopQueueGrid.padding(Spacing.m)
            }
            if let queue = model.desktopQueueStatus, !queue.autoConfigured,
               let detail = queue.detail, !detail.isEmpty {
                Text(detail).font(.kpLabel).foregroundStyle(Color.kpSecondary).textSelection(.enabled)
            }
            if let status = model.desktopAutomationStatus,
               status.roles.plan.status == "MISSING" || status.roles.review.status == "MISSING" {
                SettingsNotice(text: "任务缺失时，请在 Codex 恢复或重建并重新绑定，再刷新状态。",
                               icon: "exclamationmark.circle", tone: Color.kpOrange)
            }
            desktopErrorRows
            DisclosureGroup("领取与定时说明") {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("领取开关只影响新任务。电脑和 Codex Desktop 需保持运行，模型与权限沿用 Desktop 会话或自动任务。")
                    Text("定时检查在「管理…」中设置。关闭定时检查后不再定时唤醒；已开始的规划或评审会继续。恢复后可能立即处理到期任务。")
                    Text("本地兼容适配；Codex 升级后若不兼容，请到 Codex 控制定时任务。")
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Spacing.xs)
            }
            .font(.kpLabel).foregroundStyle(Color.kpSecondary)
        }
    }

    private var desktopManageAction: some View {
        HStack(spacing: Spacing.s) {
            if model.desktopQueueInFlight || model.desktopAutomationInFlight {
                ProgressView().controlSize(.small)
            }
            Button("管理…") { openRoleSheet(.desktop) }
                .controlSize(.small).accessibilityLabel("管理 Desktop 自动领取")
        }
    }

    private var desktopQueueGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.l, verticalSpacing: Spacing.s) {
            GridRow {
                Text("角色")
                Text(model.desktopQueueError != nil && model.desktopQueueStatus != nil ? "等待领取（上次读取）" : "等待领取")
                Text("定时检查")
                Text("运行安排")
            }
            .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            desktopQueueRow("规划", count: model.desktopQueueStatus?.queue.plan, role: .plan)
            desktopQueueRow("评审", count: model.desktopQueueStatus?.queue.review, role: .review)
        }
    }

    private func desktopQueueRow(_ title: String, count: Int?, role: DesktopAutomationRole) -> some View {
        let state = model.desktopAutomationStatus?.roles.status(for: role)
        return GridRow {
            Text(title).fontWeight(.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(count.map { "\($0) 项" } ?? "未读取").monospacedDigit()
                .accessibilityLabel("\(title)等待领取，\(count.map(String.init) ?? "未读取")")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(state?.statusText ?? "未读取")
                .accessibilityLabel("\(title)定时检查，\(state?.statusText ?? "未读取")")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(state.map { $0.scheduleSummary.isEmpty ? "未提供" : $0.scheduleSummary } ?? "未读取")
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help([state?.timeZone, "Codex 可能提前或延后几分钟启动。"]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
        }
        .font(.kpBody)
    }

    @ViewBuilder
    private var desktopErrorRows: some View {
        if let error = model.desktopQueueError {
            SettingsNotice(text: error, icon: "exclamationmark.circle.fill", tone: Color.kpRed)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let error = model.desktopAutomationError {
            SettingsNotice(text: error, icon: "exclamationmark.circle.fill", tone: Color.kpRed)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 管理面板：两个定时检查开关、「修改运行时间…」、聊天入口与「刷新状态」，全部即时生效，只有「完成」。
    private var desktopSheet: some View {
        SettingsManageSheet(title: "管理 · Desktop 自动领取",
                            scope: "定时检查开关即时生效，运行时间需单独保存。",
                            idealHeight: 440,
                            onDone: { closeRoleSheet() }) {
            desktopManageSection
        }
    }

    @ViewBuilder
    private var desktopManageSection: some View {
        Section {
            desktopAutomationToggle("自动规划定时检查", role: .plan)
            desktopAutomationToggle("自动 Review 定时检查", role: .review)
            if let status = model.desktopAutomationStatus,
               (!status.supported || !status.roles.plan.controllable || !status.roles.review.controllable),
               !status.detail.isEmpty {
                Text(status.detail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.desktopAutomationStatus == nil {
                Text(model.desktopAutomationInFlight ? "正在读取定时检查状态…" : "尚未读取定时检查状态，暂不可控制。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("定时检查")
        } footer: {
            Text("关闭后，已开始的规划或 Review 会继续。")
        }
        Section {
            // 规划与 Review 共用一个「修改运行时间…」，打开后各有自己的编辑区（ui-spec §4.9 行结构）。
            // 草稿由本视图持有，关闭面板、折叠都不丢。
            DisclosureGroup {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    Text("自动规划").font(.kpLabel.weight(.semibold)).foregroundStyle(Color.kpSecondary)
                    DesktopAutomationScheduleEditor(
                        role: .plan, status: model.desktopAutomationStatus?.roles.status(for: .plan),
                        draft: $desktopPlanScheduleDraft)
                    Divider()
                    Text("自动 Review").font(.kpLabel.weight(.semibold)).foregroundStyle(Color.kpSecondary)
                    DesktopAutomationScheduleEditor(
                        role: .review, status: model.desktopAutomationStatus?.roles.status(for: .review),
                        draft: $desktopReviewScheduleDraft)
                }
                .padding(.top, Spacing.s)
            } label: {
                SettingsDisclosureLabel(desktopScheduleDirty ? "修改运行时间… · 有未保存改动" : "修改运行时间…",
                                        summary: "运行安排、保存、在 Codex 中提前执行")
            }
            HStack(spacing: Spacing.m) {
                desktopThreadLink("打开规划聊天", threadID: model.desktopQueueStatus?.plannerThreadId)
                desktopThreadLink("打开 Review 聊天", threadID: model.desktopQueueStatus?.reviewThreadId)
                Button("刷新状态") {
                    Task {
                        await model.refreshDesktopAutomation()
                        await model.refreshDesktopQueue()
                    }
                }
                .disabled(model.desktopQueueInFlight || model.desktopAutomationInFlight)
                if model.desktopQueueInFlight || model.desktopAutomationInFlight {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            desktopErrorRows
        } header: {
            Text("运行安排与聊天")
        }
    }

    /// 任一角色的运行时间草稿与已读到的真实安排不同 = 有未保存改动（P5）。
    private var desktopScheduleDirty: Bool {
        let planSaved = model.desktopAutomationStatus?.roles.plan.schedule
        let reviewSaved = model.desktopAutomationStatus?.roles.review.schedule
        let planDirty = desktopPlanScheduleDraft.map { $0.schedule != planSaved } ?? false
        let reviewDirty = desktopReviewScheduleDraft.map { $0.schedule != reviewSaved } ?? false
        return planDirty || reviewDirty
    }

    /// 定时检查开关行：标题加其下「状态 · 运行安排 · 时区」，开关在右。运行时间编辑在面板里共用的折叠里。
    private func desktopAutomationToggle(_ title: String, role: DesktopAutomationRole) -> some View {
        let status = model.desktopAutomationStatus?.roles.status(for: role)
        let controllable = model.desktopAutomationStatus?.supported == true
            && status?.controllable == true && status?.enabled != nil
            && ["ACTIVE", "PAUSED"].contains(status?.status ?? "")
        let detail = [status?.statusText ?? "未读取", status?.scheduleSummary, status?.timeZone]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: Spacing.s) {
            Toggle(isOn: Binding(
                get: { status?.enabled ?? false },
                set: { value in Task { await model.setDesktopAutomation(role, enabled: value) } })) {
                    SettingsRowLabel(title: title, detail: detail)
                }
                .disabled(!controllable || model.desktopAutomationInFlight)
                .accessibilityLabel(title)
            if let status, !controllable, !status.detail.isEmpty {
                Text(status.detail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func desktopThreadLink(_ title: String, threadID: String?) -> some View {
        if let threadID, !threadID.isEmpty,
           let url = URL(string: "codex://threads/\(threadID)") {
            Link(title, destination: url).font(.kpBody)
        }
    }

    // MARK: 面板的打开、取消与关闭

    @ViewBuilder
    private func roleSheetContent(_ sheet: RoleSheet) -> some View {
        switch sheet {
        case .planner: plannerSheet
        case .exec: execSheet
        case .review: reviewSheet
        case .desktop: desktopSheet
        }
    }

    /// 打开面板：先清上次的保存错误，再读取一次已保存值作草稿起点（P2）。
    /// 执行面板同时复位播种旗标并触发 Plus 目录读取（目录只在该面板打开时读取）。
    private func openRoleSheet(_ sheet: RoleSheet) {
        activeSheet = sheet
        switch sheet {
        case .planner:
            plannerSaveError = nil
            Task { await loadPlanner() }
        case .exec:
            execSaveError = nil
            execDraftSeeded = false
            Task { await loadExecConfig() }
        case .review:
            reviewSaveError = nil
            Task { await loadReview() }
        case .desktop:
            Task {
                await model.refreshDesktopAutomation()
                await model.refreshDesktopQueue()
            }
        }
    }

    /// 取消：丢弃草稿并以已读到的已保存值重播种（不发请求），关闭面板。
    private func cancelRoleSheet(_ sheet: RoleSheet) {
        switch sheet {
        case .planner:
            seedPlannerDrafts()
            plannerSaveError = nil
        case .exec:
            seedExecDrafts()
            execSaveError = nil
        case .review:
            seedReviewDrafts()
            reviewSaveError = nil
        case .desktop:
            break
        }
        closeRoleSheet()
    }

    /// 关闭面板（取消、保存成功、Desktop「完成」共用）；作废在途的 Plus 目录读取。
    private func closeRoleSheet() {
        activeSheet = nil
        invalidatePiDesktopCatalog()
    }

    private var plannerSheet: some View {
        SettingsEditSheet(
            title: "编辑 · 规划",
            icon: "list.bullet.clipboard", scope: "用于新建规划请求",
            cancelAccessibilityLabel: "取消编辑规划",
            saveAccessibilityLabel: "保存规划配置",
            idealHeight: 460,
            canSave: plannerLoaded && plannerSaveIssue == nil && !model.plannerLoading && !model.plannerSaving,
            blockReason: plannerLoaded ? plannerSaveIssue : nil,
            statusText: plannerSavedText,
            saveError: plannerSaveError,
            saving: model.plannerSaving,
            loading: model.plannerLoading,
            onCancel: { cancelRoleSheet(.planner) },
            onSave: { Task { if await savePlanner() { closeRoleSheet() } } }
        ) {
            plannerSection
        }
    }

    private var execSheet: some View {
        SettingsEditSheet(
            title: "编辑 · 执行",
            icon: "terminal", scope: "用于新建执行轮次",
            cancelAccessibilityLabel: "取消编辑执行",
            saveAccessibilityLabel: "保存执行配置",
            idealHeight: 540,
            canSave: execLoaded && execCaps != nil && execIssue(execCaps) == nil && !execLoading && !savingExec,
            blockReason: (execLoaded && execCaps != nil) ? execIssue(execCaps) : nil,
            statusText: execStatusText,
            saveError: execSaveError,
            saving: savingExec,
            loading: execLoading && !execDraftSeeded,
            onCancel: { cancelRoleSheet(.exec) },
            onSave: { Task { if await saveExecConfig() { closeRoleSheet() } } }
        ) {
            execSection
        }
    }

    private var reviewSheet: some View {
        SettingsEditSheet(
            title: "编辑 · 评审",
            icon: "checkmark.seal", scope: "用于新建评审请求",
            cancelAccessibilityLabel: "取消编辑评审",
            saveAccessibilityLabel: "保存 Review 配置",
            idealHeight: 400,
            canSave: reviewLoaded && reviewIssue == nil && !reviewLoading && !reviewSaving,
            blockReason: reviewLoaded ? reviewIssue : nil,
            statusText: "当前生效：\(reviewEffectiveText)",
            saveError: reviewSaveError,
            saving: reviewSaving,
            loading: reviewLoading,
            onCancel: { cancelRoleSheet(.review) },
            onSave: { Task { if await saveReview() { closeRoleSheet() } } }
        ) {
            reviewSection
        }
    }

    private var desktopInheritedConfig: some View {
        Group {
            SettingsFieldRow("模型与思考等级", "继承 Desktop 会话/自动任务")
            SettingsFieldRow("权限", "继承 Desktop 会话/自动任务")
            Text("请在 Codex Desktop 配置对应会话或自动任务；保存只影响之后创建的请求。")
                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 本机 MCP 服务

    private func localConnections(wide: Bool) -> some View {
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.m))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.l))
        return layout {
            SettingsPanel("本机 MCP 服务", systemImage: "network", fillHeight: wide) {
                HStack(spacing: Spacing.s) {
                    Circle().fill(mcpManager.status.running ? Color.kpGreen : Color.kpGray)
                        .frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(mcpServiceTitle).font(.kpSection)
                    Spacer(minLength: 0)
                    if mcpManager.status.running && mcpManager.status.owned {
                        Button("停止服务") { mcpManager.stop() }
                            .accessibilityLabel("停止本机 MCP 服务")
                    } else if !mcpManager.status.running {
                        Button("启动服务") { mcpManager.start() }
                            .accessibilityLabel("启动本机 MCP 服务")
                    }
                }
                if !mcpServiceDetail.isEmpty {
                    Text(mcpServiceDetail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        .textSelection(.enabled)
                }
                Text("供运行端与调度台双向通信，处理运行控制和任务操作。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                    .help("标准 MCP 双向通信服务（kp_runtime_* 控制域与 kp_task_* 任务域）。")
                if let error = mcpManager.status.error {
                    SettingsNotice(text: error, icon: "exclamationmark.triangle.fill", tone: .kpRed)
                    Button("重试") { mcpManager.retry() }
                        .accessibilityLabel("重试启动 MCP 服务")
                }
            }
            SettingsPanel("Plus 控制面", systemImage: "cable.connector", fillHeight: wide) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(piDesktopProbeControlText ?? "未探测").font(.kpBody.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer(minLength: 0)
                    if piDesktopProbeLoading { ProgressView().controlSize(.small) }
                    Button(piDesktopProbeLoading ? "连接中…" : "连接 Plus") {
                        Task { await probePiDesktopConnection(connectionFile: savedPiDesktopConnectionFile) }
                    }
                    .fixedSize().disabled(piDesktopProbeLoading)
                    .accessibilityLabel("连接并探测 Pi-Desktop-Plus")
                }
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(verbatim: (savedPiDesktopConnectionFile as NSString).abbreviatingWithTildeInPath)
                        .font(.kpLabel.monospaced()).textSelection(.enabled).help("已保存的连接文件")
                    Text("本版本不需要会话挂接").font(.kpLabel)
                }
                .foregroundStyle(Color.kpSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 「连接 Plus」探测用的连接文件：已保存的路径，没保存过用默认路径；未保存的草稿路径不参与。
    private var savedPiDesktopConnectionFile: String {
        let saved = (execConfig?.piDesktop?.connectionFile ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? ExecPiDesktopConfig.defaultConnectionFile : saved
    }

    private var mcpServiceTitle: String {
        guard mcpManager.status.running else { return "已停止" }
        return mcpManager.status.owned ? "运行中" : "运行中（外部服务）"
    }

    /// 状态行说明：服务地址、PID；外部管理的服务另起一行说明只读。
    private var mcpServiceDetail: String {
        var lines: [String] = []
        let facts = [mcpManager.status.url, mcpManager.status.pid.map { "PID \($0)" }].compactMap { $0 }
        if !facts.isEmpty { lines.append(facts.joined(separator: " · ")) }
        if mcpManager.status.running && !mcpManager.status.owned {
            lines.append("该服务由其他进程管理；KaneoPilot 只读取状态，不会停止它。")
        }
        return lines.joined(separator: "\n")
    }

    private func iconName(for check: DoctorCheck) -> String {
        if check.skipped == true { return "minus.circle" }
        return check.ok == false ? "xmark.circle.fill" : "checkmark.circle.fill"
    }

    private func iconColor(for check: DoctorCheck) -> Color {
        if check.skipped == true { return Color.kpGray }
        return check.ok == false ? Color.kpRed : Color.kpGreen
    }

    private func accessibility(for check: DoctorCheck) -> String {
        if check.skipped == true { return "已跳过" }
        return check.ok == false ? "未通过" : "通过"
    }

    // MARK: PI 执行配置（§4.4 / protocol §5.17）

    /// 当前展示基线：存过的配置优先，从未保存时用初始默认（标「默认」）。
    private var execBase: ExecConfig? { execConfig ?? execDefaults }

    /// 「编辑 · 执行」面板正文（§4.10）：任务执行后端与各后端的模型配置，实际生效值与能力状态分开显示；
    /// 不把一个 Plus 选择表现成「全链路已切换」。保存、取消在面板脚栏。
    @ViewBuilder
    private var execSection: some View {
        Section {
            if execLoading && !execLoaded {
                HStack(spacing: Spacing.m) {
                    ProgressView()
                    Text("正在读取执行配置…")
                        .font(.kpBody)
                        .foregroundStyle(Color.kpSecondary)
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if let error = execError {
                // 读取失败：保留已有内容 + 错误原文 + 重试（§6）。
                HStack(spacing: Spacing.m) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.kpRed)
                        .accessibilityLabel("加载失败")
                    Text(error)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if execLoading {
                        ProgressView().controlSize(.small)
                    }
                    Button("重试") { Task { await loadExecConfig() } }
                        .disabled(execLoading || savingExec)
                        .accessibilityLabel("重试读取执行配置")
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if execLoaded, execCaps != nil, execBase != nil {
                // ① 任务执行后端（§5.23.3）：轮次执行的模型来源。
                LabeledContent {
                    Picker("任务执行后端", selection: $selBackend) {
                        Text("Codex CLI").tag("codex")
                        Text("Pi-Desktop-Plus（本机 MCP）").tag("pi_desktop")
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("任务执行后端")
                } label: {
                    SettingsRowLabel(title: "任务执行后端", detail: taskExecEffectiveText)
                }
                roleLegacyNotice(execLegacyBackend, fallback: "Pi-Desktop-Plus")
            } else if !execLoading && execError == nil && !execLoaded {
                Text("尚未读取执行配置")
                    .font(.kpBody)
                    .foregroundStyle(Color.kpSecondary)
            }
        } header: {
            Text("运行端")
        }
        if execLoaded, let caps = execCaps, execBase != nil {
            Section {
                if selBackend == "pi_desktop" {
                    piDesktopBlock(caps)
                } else if selBackend == "codex" {
                    if model.magpieActive {
                        // §5.33：与规划/评审同一套口径——模型由 Magpie 决定。
                        magpieTakeoverRows(role: "Codex CLI 执行",
                                           hint: "模型取 Magpie Agents 页所选；思考等级与执行权限仍按本机设置。")
                    }
                    codexExecBlock(caps)
                } else {
                    execPickers(caps)
                }
                // PI CLI 环境检查按需出现：任务执行后端选 pi 或检查有未通过项时。
                // 「派发与监控：确定性流程」降为下方脚注（controller_backend 不由 App 改写）。
                if selBackend == "pi" || (caps.checks ?? []).contains(where: { $0.ok == false }) {
                    execChecksList(caps)
                }
            } header: {
                Text("执行参数")
            } footer: {
                Text("派发、监控与交付由核心命令执行，不调用控制端模型。"
                     + "仅影响新轮次 / 新控制轮；不修改 pi、Plus 与 Codex 全局配置；"
                     + "凭据只查就绪态，不保存密钥值。")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func codexExecBlock(_ caps: ExecCapabilitiesResponse) -> some View {
        Group {
            let models = model.plannerCapabilities?.models ?? []
            if model.magpieActive {
                // §5.33：模型由 Magpie 决定，这里只保留思考等级与执行权限。
                EmptyView()
            } else if models.isEmpty {
                TextField("Codex 模型", text: $execCodexModel)
                    .font(.kpBody).textFieldStyle(.roundedBorder)
            } else {
                Picker("Codex 模型", selection: $execCodexModel) {
                    if !models.contains(where: { $0.id == execCodexModel }) {
                        Text(execCodexModel).tag(execCodexModel)
                    }
                    ForEach(models) { item in
                        if let id = item.id { Text(item.name ?? id).tag(id) }
                    }
                }
                .onChange(of: execCodexModel) { _, value in
                    let efforts = model.plannerCapabilities?.efforts(for: value) ?? []
                    if !efforts.isEmpty && !efforts.contains(execCodexEffort) {
                        execCodexEffort = efforts.first ?? ""
                    }
                }
            }
            let efforts = model.plannerCapabilities?.efforts(for: execCodexModel) ?? []
            if efforts.isEmpty {
                TextField("Codex 思考等级", text: $execCodexEffort)
                    .font(.kpBody).textFieldStyle(.roundedBorder)
                Text("模型能力未验证；保存时由核心校验。")
                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            } else {
                Picker("Codex 思考等级", selection: $execCodexEffort) {
                    if !efforts.contains(execCodexEffort) { Text(execCodexEffort).tag(execCodexEffort) }
                    ForEach(efforts, id: \.self) { Text($0).tag($0) }
                }
            }
            Picker("执行权限", selection: $execCodexSandbox) {
                if !ExecCodexConfig.sandboxModes.contains(execCodexSandbox) {
                    Text(ExecCodexConfig.sandboxLabel(for: execCodexSandbox)).tag(execCodexSandbox)
                }
                ForEach(ExecCodexConfig.sandboxModes, id: \.self) { mode in
                    Text(ExecCodexConfig.sandboxLabel(for: mode)).tag(mode)
                }
            }
            .accessibilityLabel("Codex 执行权限")
            Text(execCodexSandbox == "danger-full-access"
                 ? "无沙箱使用当前账户的文件与网络权限，可用于原生构建；仅影响新轮次。"
                 : "受限沙箱限制文件写入与网络访问；原生构建需要系统权限时，可选择无沙箱。仅影响新轮次。")
                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
            SettingsFieldRow("Codex CLI", caps.codex.map { "\($0.path ?? "未找到")（\($0.version ?? "未知")）" } ?? "未上报")
            SettingsFieldRow("已保存配置就绪态", caps.codex?.detail ?? "未检测")
            Button("检测已保存配置") { Task { await refreshExecCapabilities() } }
                .disabled(execLoading || savingExec)
        }
    }

    /// §5.24.1：任务执行后端实际生效值（已保存配置，不是草稿）。
    private var taskExecEffectiveText: String {
        guard let base = execConfig else {
            return "当前生效：Pi CLI（缺省，未保存）"
        }
        let saved = base.updatedAt == nil
            ? "默认（未保存）" : "已保存 \(TimeFormat.fullString(base.updatedAt))"
        return "当前生效：\(RoleBackend.label(base.effectiveBackend))（\(saved)）"
    }

    /// v3 §5.23.3 pi_desktop 分支：连接文件（mcp-control.json）+ provider/
    /// model/thinking_level/permission_mode + 只读「检测」。
    @ViewBuilder
    private func piDesktopBlock(_ caps: ExecCapabilitiesResponse) -> some View {
        LabeledContent("模型配置方式") {
            Picker("模型配置方式", selection: $pdModelSource) {
                Text("跟随 Plus 当前模型").tag("inherit")
                Text("临时指定模型").tag("custom")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("执行环境 Plus 模型配置方式")
        }
        .font(.kpBody)
        Text(pdModelSource == "inherit"
             ? "跟随 Plus 当前默认服务商与模型：Magpie 接管时就是 Magpie Agents 页选中的模型，换模型不必改这里。"
             : "临时指定模型只对任务执行生效：从 Plus 本地目录挑一个模型，不改变 Magpie 的全局选择。")
            .font(.kpLabel)
            .foregroundStyle(Color.kpSecondary)
            .fixedSize(horizontal: false, vertical: true)

        if pdModelSource == "inherit" {
            if let resolved = piDesktopCatalog?.resolvedDefault {
                SettingsFieldRow("Plus 默认模型", "\(resolved.providerId) / \(resolved.modelId) · \(resolved.thinkingLevel)")
            } else if let detail = piDesktopCatalog?.defaultDetail {
                SettingsNotice(text: "默认模型解析提示：\(detail)", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                SettingsFieldRow("Plus 默认模型", "未解析（切换时自动动态解析）")
            }
        } else {
            LabeledContent("服务商") {
                HStack(spacing: Spacing.s) {
                    TextField("服务商", text: $pdProviderId)
                        .labelsHidden()
                        .font(.kpBody)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("PI-Desktop 服务商").help("provider_id")
                    if !catalogProviders.isEmpty {
                        Menu {
                            ForEach(filteredCatalogProviders) { provider in
                                Button(provider.name.map { "\($0)（\(provider.id)）" } ?? provider.id) {
                                    pdProviderId = provider.id
                                }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .menuIndicator(.hidden)
                        .help("选择 Plus provider")
                    }
                }
            }
            .font(.kpBody)
            LabeledContent("模型") {
                HStack(spacing: Spacing.s) {
                    if !catalogModels.isEmpty {
                        Button {
                            modelSearchText = ""
                            modelPopoverPresented = true
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .buttonStyle(.borderless)
                        .help("选择 Plus 模型")
                        .popover(isPresented: $modelPopoverPresented) {
                            VStack(alignment: .leading, spacing: Spacing.s) {
                                TextField("搜索模型", text: $modelSearchText)
                                    .textFieldStyle(.roundedBorder)
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 0) {
                                        ForEach(filteredCatalogModels) { model in
                                            Button {
                                                pdModelId = model.id
                                                modelPopoverPresented = false
                                            } label: {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(model.name ?? model.id)
                                                    Text(model.id).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .buttonStyle(.plain)
                                            .padding(.vertical, 5)
                                        }
                                    }
                                }
                                .frame(width: 320, height: 240)
                            }
                            .padding(Spacing.m)
                        }
                    }
                    TextField("模型", text: $pdModelId)
                        .labelsHidden()
                        .font(.kpBody)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("PI-Desktop 模型").help("model_id")
                }
            }
            .font(.kpBody)
            Picker("思考等级", selection: $pdThinkingLevel) {
                if !pdThinkingLevel.isEmpty && !piDesktopThinkingOptions.contains(pdThinkingLevel) {
                    Text("\(pdThinkingLevel)（当前值）").tag(pdThinkingLevel)
                }
                ForEach(piDesktopThinkingOptions, id: \.self) { level in
                    Text(level).tag(level)
                }
            }
            .accessibilityLabel("PI-Desktop 思考等级").help("thinking_level")
            if let scopeText = piDesktopThinkingScopeText {
                Text(scopeText)
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // permission_mode 首次须用户显式保存（草稿空 = 未选择，不自动 auto）。
        Picker("权限模式", selection: $pdPermissionMode) {
            Text("未选择").tag("")
            Text("询问").tag("ask")
            Text("接受编辑").tag("accept-edits")
            Text("自动").tag("auto")
        }
        .accessibilityLabel("权限模式").help("permission_mode")
        if pdPermissionMode.isEmpty {
            SettingsNotice(text: "首次保存前需选择权限模式", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
        }

        // §5.27：一次性 AI 处理（合并冲突 / 构建失败 / 检查失败）可单独指定模型，
        // 只覆盖模型与思考等级，其余字段仍跟随通用执行配置。
        DisclosureGroup(isExpanded: $pdOneShotExpanded) {
            Toggle("单独指定模型", isOn: $pdOneShotEnabled)
                .font(.kpBody)
                .accessibilityLabel("一次性 AI 处理单独指定模型")
            if pdOneShotEnabled {
                LabeledContent("模型") {
                    HStack(spacing: Spacing.s) {
                        if !catalogModels.isEmpty {
                            Menu {
                                ForEach(catalogModels) { model in
                                    Button(model.name.map { "\($0)（\(model.id)）" } ?? model.id) {
                                        pdOneShotModelId = model.id
                                    }
                                }
                            } label: {
                                Image(systemName: "list.bullet")
                            }
                            .menuIndicator(.hidden)
                            .help("选择一次性处理模型")
                        }
                        TextField("模型", text: $pdOneShotModelId)
                            .labelsHidden()
                            .font(.kpBody)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("一次性处理模型").help("model_id")
                    }
                }
                .font(.kpBody)
                Picker("思考等级", selection: $pdOneShotThinking) {
                    Text("跟随当前值").tag("")
                    if !pdOneShotThinking.isEmpty && !piDesktopThinkingOptions.contains(pdOneShotThinking) {
                        Text("\(pdOneShotThinking)（当前值）").tag(pdOneShotThinking)
                    }
                    ForEach(piDesktopThinkingOptions, id: \.self) { level in
                        Text(level).tag(level)
                    }
                }
                .accessibilityLabel("一次性处理思考等级").help("thinking_level")
                Text("三类一次性处理共用；保存后只影响新的候选，已确认的轮次继续用冻结配置。")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } label: {
            SettingsDisclosureLabel(
                "一次性 AI 处理（小修复）",
                summary: pdOneShotEnabled
                    ? "\(pdOneShotModelId.isEmpty ? "未选模型" : pdOneShotModelId) · \(pdOneShotThinking.isEmpty ? "当前思考等级" : pdOneShotThinking)"
                    : "跟随通用执行配置")
        }

        DisclosureGroup(isExpanded: $pdAdvancedExpanded) {
            TextField("连接文件路径（默认 ~/.pi-desktop-plus/mcp-control.json）",
                      text: $pdConnectionFile)
                .font(.kpBody)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("PI-Desktop 连接文件路径")
            Text("默认路径：~/.pi-desktop-plus/mcp-control.json；切换到 Plus 后自动读取，只读且不会写入全局配置")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            SettingsDisclosureLabel("连接文件路径（随执行配置保存）",
                                    summary: pdConnectionFile.isEmpty ? "默认路径" : pdConnectionFile)
        }

        // 状态行：圆点加目录读取结果，其下是就绪态与检测对象；两个动作在右。
        SettingsRow(piDesktopCatalogStatus.text,
                    detail: [piDesktopCapsText(caps), piDesktopDetectionText].joined(separator: "\n"),
                    status: piDesktopCatalogStatus.color) {
            HStack(spacing: Spacing.s) {
                if execLoading || piDesktopCatalogLoading {
                    ProgressView().controlSize(.small)
                }
                Button("检测已保存配置") { Task { await refreshExecCapabilities() } }
                    .disabled(execLoading || savingExec)
                    .help("exec-capabilities：只读连接文件并核对服务/工具清单；"
                          + "token 仅在内存使用，不显示不保存")
                    .accessibilityLabel("检测已保存的 Pi-Desktop-Plus 配置")
                Button(piDesktopCatalogLoading ? "读取中…" : "重新获取") {
                    Task { await refreshPiDesktopCatalog() }
                }
                .disabled(piDesktopCatalogLoading || savingExec)
            }
        }
    }

    /// Plus 目录读取状态：失败为红、需处理为橙、已读取为绿、未读取为灰；文字取原有各状态的措辞。
    private var piDesktopCatalogStatus: (text: String, color: Color) {
        if let error = piDesktopCatalogError { return (error, Color.kpRed) }
        if let notice = piDesktopCatalogNotice { return (notice, Color.kpOrange) }
        if let catalog = piDesktopCatalog {
            return catalog.selectedProvider == nil
                ? ("未取得可用 provider", Color.kpOrange)
                : ("已读取 Plus 目录：\(catalogModels.count) 个模型", Color.kpGreen)
        }
        return ("Plus 未读取", Color.kpGray)
    }

    /// pi_desktop 就绪态行（旧核心未返回 → 「未上报」）。
    private func piDesktopCapsText(_ caps: ExecCapabilitiesResponse) -> String {
        guard let info = caps.piDesktop else {
            return "核心未上报 pi_desktop 就绪态"
        }
        switch info.available {
        case true:
            return info.detail ?? "pi_desktop 后端可用"
        case false:
            return "pi_desktop 后端不可用：\(info.detail ?? info.reason ?? "原因未知")"
        default:
            return "pi_desktop 就绪态未知"
        }
    }

    private var catalogProviders: [PiDesktopCatalogProvider] {
        piDesktopCatalog?.providers.filter { $0.enabled != false } ?? []
    }

    private var filteredCatalogProviders: [PiDesktopCatalogProvider] {
        let query = providerSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return catalogProviders }
        return catalogProviders.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || ($0.name ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private var catalogModels: [PiDesktopCatalogModel] {
        piDesktopCatalog?.selectedModels ?? []
    }

    private var filteredCatalogModels: [PiDesktopCatalogModel] {
        let query = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return catalogModels }
        return catalogModels.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || ($0.name ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private var piDesktopThinkingOptions: [String] {
        guard let model = catalogModels.first(where: { $0.id == pdModelId }) else {
            return Self.piDesktopThinkingLevels
        }
        let levels = model.thinkingLevels ?? []
        return levels.isEmpty ? Self.piDesktopThinkingLevels : levels
    }

    private var piDesktopThinkingScopeText: String? {
        guard let model = catalogModels.first(where: { $0.id == pdModelId }),
              (model.thinkingLevels ?? []).isEmpty else { return nil }
        return "支持范围未确认：当前 Plus 目录未提供该模型的思考等级。"
    }

    private func ensurePiDesktopConnectionFile() {
        guard pdConnectionFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        settingDefaultConnectionFile = true
        pdConnectionFile = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".pi-desktop-plus/mcp-control.json")
    }

    private func invalidatePiDesktopCatalog(clear: Bool = true) {
        piDesktopCatalogGeneration += 1
        piDesktopCatalogRevision += 1
        piDesktopCatalogLoading = false
        if clear { piDesktopCatalog = nil }
    }

    /// §4.10/§5.24.1：任务执行或控制端任一为 Plus 时，页面上就存在 Plus 五字段块。
    private var plusBlockInPlay: Bool {
        selBackend == "pi_desktop"
    }

    /// 读取 Plus 只读目录。响应只允许播种空草稿，且必须属于本次路径/provider 修订。
    private func refreshPiDesktopCatalog() async {
        // 目录只服务执行面板：面板没打开时（例如进入运行端页的首次读取）不读取。
        guard activeSheet == .exec, plusBlockInPlay else { return }
        ensurePiDesktopConnectionFile()
        let connection = pdConnectionFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !connection.isEmpty else { return }
        let provider = pdProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
        piDesktopCatalogGeneration += 1
        let generation = piDesktopCatalogGeneration
        let revision = piDesktopCatalogRevision
        piDesktopCatalogLoading = true
        piDesktopCatalogError = nil
        piDesktopCatalogNotice = nil
        defer {
            if generation == piDesktopCatalogGeneration { piDesktopCatalogLoading = false }
        }
        do {
            var payload: [String: Any] = ["connection_file": connection]
            // kp-mag06：inherit 下不发送草稿里的旧 provider_id（同规划/评审）。
            if pdModelSource != "inherit" && !provider.isEmpty {
                payload["provider_id"] = provider
            }
            let catalog = try await model.client.run(
                "pi-desktop-catalog", payload: payload, as: PiDesktopCatalogResponse.self)
            guard generation == piDesktopCatalogGeneration,
                  revision == piDesktopCatalogRevision,
                  activeSheet == .exec,
                  plusBlockInPlay else { return }
            piDesktopCatalog = catalog
            applyPiDesktopCatalogDefaults(catalog)
            piDesktopCatalogError = nil
        } catch {
            guard generation == piDesktopCatalogGeneration else { return }
            piDesktopCatalogError = error.coreMessage
        }
    }

    /// Probes the saved connection file (never an unsaved draft path).
    private func probePiDesktopConnection(connectionFile: String) async {
        let connection = connectionFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !connection.isEmpty else {
            piDesktopProbeControlText = "连接文件路径为空"
            return
        }
        piDesktopProbeLoading = true
        defer { piDesktopProbeLoading = false }
        do {
            let result = try await model.client.run(
                "pi-desktop-probe",
                payload: ["connection_file": connection],
                timeout: 15,
                as: PiDesktopProbeResponse.self)
            let version = result.version.map { "，版本 \($0)" } ?? ""
            if result.connected {
                piDesktopProbeControlText = result.available && result.toolsOk
                ? "已连接且就绪（\(result.detail)\(version)）"
                    : "已连接但工具不可用（\(result.detail)\(version)）"
            } else {
                piDesktopProbeControlText = "连接失败（\(result.detail)\(version)）"
            }
        } catch {
            piDesktopProbeControlText = "探测失败（\(error.coreMessage)）"
        }
    }

    private func applyPiDesktopCatalogDefaults(_ catalog: PiDesktopCatalogResponse) {
        // kp-mag06：inherit 只跟随 Plus 当前默认，不拿历史钉住字段做校验。
        let hasSavedDesktopConfig = execConfig?.piDesktop != nil && pdModelSource == "custom"
        let enabledProviders = catalog.providers.filter { $0.enabled != false }
        if hasSavedDesktopConfig {
            let currentProviderId = pdProviderId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let provider = catalog.providers.first(where: {
                $0.id == currentProviderId && $0.enabled != false
            }) else {
                piDesktopCatalogNotice = "当前服务商「\(currentProviderId)」不存在或已禁用。"
                return
            }
            let currentModelId = pdModelId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let model = provider.models?.first(where: { $0.id == currentModelId }) else {
                piDesktopCatalogNotice = "当前模型「\(currentModelId)」不在服务商「\(currentProviderId)」的 Plus 本地目录中。"
                return
            }
            let levels = model.thinkingLevels ?? []
            let currentThinkingLevel = pdThinkingLevel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !levels.isEmpty && !levels.contains(currentThinkingLevel) {
                piDesktopCatalogNotice = "当前思考等级「\(currentThinkingLevel)」不在 Plus 明示支持范围内，请重新选择。"
            }
            return
        }
        if let defaultProvider = catalog.defaultProviderId,
           !catalog.providers.contains(where: { $0.id == defaultProvider && $0.enabled != false }) {
            piDesktopCatalogNotice = "Plus 默认 provider「\(defaultProvider)」不存在或已禁用，请手动选择。"
        } else if catalog.defaultProviderId == nil && catalog.selectedProviderId == nil {
            piDesktopCatalogNotice = enabledProviders.isEmpty
                ? "Plus 没有启用的 provider。"
                : "Plus 未返回默认 provider，请手动选择。"
        }
        if pdProviderId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !hasSavedDesktopConfig,
           let selected = catalog.selectedProviderId,
           catalog.providers.contains(where: { $0.id == selected && $0.enabled != false }) {
            pdProviderId = selected
        }
        guard let provider = catalog.providers.first(where: {
            $0.id == pdProviderId && $0.enabled != false
        }) else { return }
        if pdModelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let requested = pdProviderId == catalog.defaultProviderId
                ? (catalog.defaultModelId ?? provider.defaultModelId)
                : provider.defaultModelId
            if let requested, provider.models?.contains(where: { $0.id == requested }) == true {
                pdModelId = requested
            } else if requested == nil, provider.models?.count == 1 {
                pdModelId = provider.models?.first?.id ?? ""
            } else if requested == nil {
                piDesktopCatalogNotice = "Plus 未返回 provider「\(provider.id)」的默认模型，请手动选择。"
            } else {
                piDesktopCatalogNotice = "Plus 默认模型「\(requested ?? "")」不在 provider「\(provider.id)」的本地目录中，请手动选择。"
            }
        }
        guard pdThinkingLevel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let model = provider.models?.first(where: { $0.id == pdModelId }) else { return }
        let levels = model.thinkingLevels ?? []
        if let level = model.defaultThinkingLevel,
           (levels.isEmpty || levels.contains(level)) {
            pdThinkingLevel = level
        } else if levels.count == 1 {
            pdThinkingLevel = levels[0]
        }
    }

    /// 以已保存配置（从未保存则用默认）播种执行草稿；不发请求。读取成功（旧草稿未播种时）与
    /// 面板「取消」共用。
    private func seedExecDrafts() {
        guard let base = execConfig ?? execDefaults else { return }
        selProvider = base.provider ?? ""
        selModel = base.model ?? ""
        selEffort = base.reasoningEffort ?? ""
        selPreset = base.agentPreset ?? ""
        // 2026-11-22：pi 执行不再支持。只在「确实保存过旧值」时提示；
        // 从未保存过（后端缺省 pi）直接落到新默认 Pi-Desktop-Plus，不吓人。
        if let savedExecBackend = execConfig?.effectiveBackend {
            if savedExecBackend == "codex" || savedExecBackend == "pi_desktop" {
                selBackend = savedExecBackend
                execLegacyBackend = nil
            } else {
                selBackend = "pi_desktop"
                execLegacyBackend = savedExecBackend
            }
        } else {
            selBackend = "pi_desktop"
            execLegacyBackend = nil
        }
        execCodexModel = base.codex?.model ?? execDefaults?.codex?.model ?? ""
        execCodexEffort = base.codex?.reasoningEffort ?? execDefaults?.codex?.reasoningEffort ?? ""
        execCodexSandbox = base.codex?.effectiveSandbox ?? execDefaults?.codex?.effectiveSandbox ?? "workspace-write"
        // pi_desktop 五字段草稿（旧核心未返回 → 全空）。
        pdModelSource = base.piDesktop?.effectiveModelSource ?? "custom"
        pdConnectionFile = base.piDesktop?.connectionFile ?? ""
        pdProviderId = base.piDesktop?.providerId ?? ""
        pdModelId = base.piDesktop?.modelId ?? ""
        pdThinkingLevel = base.piDesktop?.thinkingLevel ?? ""
        pdPermissionMode = base.piDesktop?.permissionMode ?? ""
        // §5.27：一次性处理覆盖（旧核心未返回 → 跟随通用配置）。
        pdOneShotModelId = base.oneShot?.modelId ?? ""
        pdOneShotThinking = base.oneShot?.thinkingLevel ?? ""
        pdOneShotEnabled = !pdOneShotModelId.isEmpty || !pdOneShotThinking.isEmpty
        execDraftSeeded = true
    }

    // 读取配置与能力；打开执行面板时复位播种旗标后调用（P2），后续「检测已保存配置」只刷新能力，不覆盖草稿。
    private func loadExecConfig() async {
        guard !savingExec else { return }
        execLoadGeneration += 1
        let generation = execLoadGeneration
        execLoading = true
        defer {
            if generation == execLoadGeneration { execLoading = false }
        }
        do {
            async let configResponse = model.client.run(
                "get-exec-config", as: GetExecConfigResponse.self)
            async let capsResponse = model.client.run(
                "exec-capabilities", as: ExecCapabilitiesResponse.self)
            let (loaded, caps) = try await (configResponse, capsResponse)
            guard generation == execLoadGeneration else { return }
            execConfig = loaded.config
            execDefaults = loaded.defaults
            execCaps = caps
            if !execDraftSeeded { seedExecDrafts() }
            execError = nil
            execLoaded = true
            if plusBlockInPlay {
                ensurePiDesktopConnectionFile()
                Task { await refreshPiDesktopCatalog() }
            }
        } catch {
            guard generation == execLoadGeneration else { return }
            execError = error.coreMessage  // 保留已有内容，不清空
        }
    }

    private func refreshExecCapabilities() async {
        guard !savingExec else { return }
        execLoadGeneration += 1
        let generation = execLoadGeneration
        execLoading = true
        defer {
            if generation == execLoadGeneration { execLoading = false }
        }
        do {
            let caps = try await model.client.run(
                "exec-capabilities", as: ExecCapabilitiesResponse.self)
            guard generation == execLoadGeneration else { return }
            execCaps = caps
            execError = nil
        } catch {
            guard generation == execLoadGeneration else { return }
            execError = error.coreMessage
        }
    }

    @ViewBuilder
    private func execPickers(_ caps: ExecCapabilitiesResponse) -> some View {
        SettingsFieldRow("PI", piSummary(caps))

        Picker("服务商", selection: Binding(
            get: { selProvider },
            set: { value in
                let previous = selProvider
                selProvider = value
                // 仅用户主动切换时联动；载入播种（previous 为空）保留已存
                // 非法值 → 警告行 + 禁用保存，不静默改写。
                if previous != "" { reconcileProviderChange(caps, provider: value) }
            }
        )) {
            ForEach(caps.providers ?? []) { provider in
                Text(provider.displayName ?? provider.id).tag(provider.id)
            }
        }
        .accessibilityLabel("服务商")

        Picker("模型", selection: Binding(
            get: { selModel },
            set: { value in
                let previous = selModel
                selModel = value
                if previous != "" { reconcileEffort(caps) }
            }
        )) {
            ForEach(execModels(caps)) { spec in
                Text(spec.name ?? spec.id).tag(spec.id)
            }
        }
        .accessibilityLabel("模型")

        // 思考等级只列当前模型支持的子集（§4.4：禁止显示不支持的等级）。
        Picker("思考等级", selection: $selEffort) {
            ForEach(execEfforts(caps), id: \.self) { effort in
                Text(effort).tag(effort)
            }
        }
        .accessibilityLabel("思考等级")

        // 预设：broken 项保留展示并写原因、禁用选择。
        Picker("预设", selection: $selPreset) {
            ForEach(caps.presets ?? []) { preset in
                Text(presetRowLabel(preset)).tag(preset.id)
                    .disabled(!preset.isAvailable)
            }
        }
        .accessibilityLabel("预设")
    }

    /// PI CLI 环境检查（§4.10）：只针对 PI CLI 分支；按需出现（后端选 pi 或有未通过项），有未通过项时初始展开。
    @ViewBuilder
    private func execChecksList(_ caps: ExecCapabilitiesResponse) -> some View {
        let checks = caps.checks ?? []
        let inUse = selBackend == "pi"
        let wanted = checks.contains { $0.ok == false }
        DisclosureGroup(isExpanded: $execChecksOpen) {
            Text("仅 PI CLI 分支使用；不阻挡其他后端保存。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
            ForEach(checks) { check in
                HStack(spacing: Spacing.m) {
                    Image(systemName: iconName(for: check))
                        .foregroundStyle(iconColor(for: check))
                        .accessibilityLabel(accessibility(for: check))
                    Text(execCheckName(check.name))
                        .font(.kpBody)
                    Spacer(minLength: 0)
                    // credential detail 只含变量名 + present/missing（核心已保证）。
                    Text(check.detail ?? "")
                        .font(.kpSmall)
                        .foregroundStyle(Color.kpSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
        } label: {
            SettingsDisclosureLabel("PI CLI 环境检查",
                                    summary: inUse ? "\(checks.count) 项" : "\(checks.count) 项 · 当前后端不使用")
        }
        .onChange(of: wanted, initial: true) { _, open in
            if open {
                if !execChecksAutoOpened {
                    execChecksOpen = true
                    execChecksAutoOpened = true
                }
            } else {
                execChecksAutoOpened = false
            }
        }
    }

    /// 保存：全量四字段提交；成功 toast（仅影响新轮次）并返回 true，面板随之关闭；
    /// 失败把核心 error 原文放进面板脚栏（execSaveError）、草稿保留、返回 false。
    private func saveExecConfig() async -> Bool {
        guard execIssue(execCaps) == nil else { return false }
        execSaveError = nil
        // 保存开始即使在途读取失效，避免其返回的旧配置/能力覆盖本次提交。
        execLoadGeneration += 1
        let saveGeneration = execLoadGeneration
        execLoading = false
        savingExec = true
        defer { savingExec = false }
        do {
            var payload: [String: Any]
            // §5.24.1：两个选择分别提交，互不覆盖。
            payload = ["backend": selBackend]
            // §5.27：一次性处理覆盖与后端无关，单独提交（空对象=跟随通用配置）。
            let oneShotFields: [String: String] = pdOneShotEnabled ? oneShotDraft.fields : [:]
            payload["one_shot"] = oneShotFields
            if selBackend == "pi_desktop" {
                // 桌面保存只提交桌面五字段；CLI 草稿由核心保留。
                payload["pi_desktop"] = piDesktopDraft.fields
            } else if selBackend == "codex" {
                payload["codex"] = codexExecDraft.fields
            } else {
                // CLI 保存不携带空桌面块；核心保留已保存的桌面分支。
                payload["provider"] = selProvider
                payload["model"] = selModel
                payload["reasoning_effort"] = selEffort
                payload["agent_preset"] = selPreset
            }
            let response = try await model.client.run(
                "set-exec-config", payload: payload,
                as: GetExecConfigResponse.self)
            guard saveGeneration == execLoadGeneration else { return true }
            execConfig = response.config
            execDefaults = response.defaults ?? execDefaults
            // 凭据检查针对当前生效 provider，保存后静默刷新能力快照。
            execLoadGeneration += 1
            let capsGeneration = execLoadGeneration
            execLoading = true
            defer {
                if capsGeneration == execLoadGeneration { execLoading = false }
            }
            if let refreshed = try? await model.client.run(
                "exec-capabilities", as: ExecCapabilitiesResponse.self) {
                if capsGeneration == execLoadGeneration { execCaps = refreshed }
            }
            model.showToast("已保存执行配置（仅影响新轮次 / 新控制轮）")
            return true
        } catch {
            execSaveError = error.coreMessage  // 草稿保留，面板不关
            return false
        }
    }

    /// §5.27：页面上的「一次性 AI 处理」模型覆盖草稿。
    private var oneShotDraft: ExecOneShotConfig {
        ExecOneShotConfig(modelId: emptyToNil(pdOneShotModelId.trimmingCharacters(in: .whitespacesAndNewlines)),
                          thinkingLevel: emptyToNil(pdOneShotThinking))
    }

    /// 页面上的 Plus 五字段草稿（执行与 Plus 控制端共用同一已保存块）。
    /// kp-mag06：inherit 模式只保存连接文件与权限，三个模型字段一律留空。
    private var piDesktopDraft: ExecPiDesktopConfig {
        let inherit = pdModelSource == "inherit"
        return ExecPiDesktopConfig(
            modelSource: pdModelSource,
            connectionFile: emptyToNil(pdConnectionFile),
            providerId: inherit ? nil : emptyToNil(pdProviderId),
            modelId: inherit ? nil : emptyToNil(pdModelId),
            thinkingLevel: inherit ? nil : emptyToNil(pdThinkingLevel),
            permissionMode: emptyToNil(pdPermissionMode))
    }

    // MARK: 能力联动与校验

    private func execModels(_ caps: ExecCapabilitiesResponse) -> [ExecModel] {
        (caps.providers?.first(where: { $0.id == selProvider })?.models) ?? []
    }

    private func execEfforts(_ caps: ExecCapabilitiesResponse) -> [String] {
        caps.efforts(provider: selProvider, model: selModel)
    }

    /// provider 切换联动：新 provider 下当前模型非法 → 清空并取首个模型，
    /// 思考等级随之收敛到新模型支持子集。未知 provider（已存配置被 PI 删除）
    /// → 保留原值，交给警告行 + 禁用保存。
    private func reconcileProviderChange(
        _ caps: ExecCapabilitiesResponse, provider: String
    ) {
        guard let spec = caps.providers?.first(where: { $0.id == provider })
        else { return }
        if !(spec.models ?? []).contains(where: { $0.id == selModel }) {
            selModel = spec.models?.first?.id ?? ""
            selEffort = caps.efforts(provider: provider, model: selModel)
                .first ?? ""
        } else {
            reconcileEffort(caps)
        }
    }

    /// 模型切换联动：清空模型不支持的思考等级选择。
    private func reconcileEffort(_ caps: ExecCapabilitiesResponse) {
        let efforts = caps.efforts(provider: selProvider, model: selModel)
        if !efforts.contains(selEffort) {
            selEffort = efforts.first ?? ""
        }
    }

    /// 保存禁用判定（§4.10）：两个选择各自校验，不互相推断。
    /// - Plus 五字段：只要页面上存在 Plus 块（执行或控制端为 Plus）就校验
    ///   结构与权限显式选择；不受 PI CLI 顶层 ok 阻挡（T3.3）。
    /// - PI CLI：任务执行为 pi 时只保留历史配置读取，须显式改选 Plus 或 Codex CLI。
    private func execIssue(_ caps: ExecCapabilitiesResponse?) -> String? {
        guard let caps else { return "执行配置能力未加载" }
        if selBackend == "codex" {
            if emptyToNil(execCodexModel) == nil { return "Codex 模型不能为空" }
            if emptyToNil(execCodexEffort) == nil { return "Codex 思考等级不能为空" }
            if !ExecCodexConfig.sandboxModes.contains(execCodexSandbox) { return "请选择 Codex 执行权限" }
            if let efforts = model.plannerCapabilities?.efforts(for: execCodexModel),
               !efforts.isEmpty, !efforts.contains(execCodexEffort) {
                return "模型 \(execCodexModel) 不支持思考等级「\(execCodexEffort)」"
            }
            return nil
        }
        if plusBlockInPlay {
            if let plusIssue = piDesktopDraftIssue { return plusIssue }
            return nil
        }
        if (caps.checks ?? []).contains(where: { $0.ok == false }) {
            let failed = (caps.checks ?? []).filter { $0.ok == false }
                .map { execCheckName($0.name) }
            return failed.isEmpty
                ? "PI 执行环境检查未通过"
                : "PI 执行环境检查未通过：\(failed.joined(separator: "、"))"
        }
        return cliCombinationIssue(caps)
    }

    /// PI CLI 四字段组合校验（provider/模型/思考等级/预设，不自动降级）。
    private func cliCombinationIssue(_ caps: ExecCapabilitiesResponse) -> String? {
        guard let provider = caps.providers?.first(where: { $0.id == selProvider })
        else { return "provider「\(selProvider)」不在当前 PI 能力列表" }
        guard let spec = (provider.models ?? [])
            .first(where: { $0.id == selModel })
        else { return "模型「\(selModel)」不在 provider \(selProvider) 的能力列表" }
        guard (spec.reasoningEfforts ?? []).contains(selEffort)
        else { return "模型 \(selModel) 不支持思考等级「\(selEffort)」" }
        guard let preset = (caps.presets ?? [])
            .first(where: { $0.id == selPreset })
        else { return "预设「\(selPreset)」不在当前列表" }
        if let broken = preset.broken {
            return "预设「\(preset.name ?? preset.id)」不可用：\(broken)"
        }
        return nil
    }

    /// Plus 五字段结构校验 + permission_mode 显式选择（草稿；不作服务探测）。
    private var piDesktopDraftIssue: String? {
        if let path = emptyToNil(pdConnectionFile) {
            if !path.hasPrefix("/") { return "连接文件必须是绝对路径" }
        }
        if pdModelSource == "custom" {
            if emptyToNil(pdProviderId) == nil { return "服务商不能为空" }
            if emptyToNil(pdModelId) == nil { return "模型不能为空" }
            if emptyToNil(pdThinkingLevel) == nil { return "思考等级不能为空" }
        }
        if pdPermissionMode.isEmpty {
            return "请先选择权限模式"
        }
        return nil
    }

    /// 空白视为未填（草稿 → 可选字段用）。
    private func emptyToNil(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func piSummary(_ caps: ExecCapabilitiesResponse) -> String? {
        guard caps.pi?.path != nil || caps.pi?.version != nil else { return nil }
        let path = caps.pi?.path ?? "未找到"
        let version = caps.pi?.version ?? "未知"
        if let home = caps.pi?.home, !home.isEmpty {
            return "\(path)（\(version) · \(home)）"
        }
        return "\(path)（\(version)）"
    }

    private var codexExecDraft: ExecCodexConfig {
        ExecCodexConfig(model: execCodexModel, reasoningEffort: execCodexEffort,
                        sandbox: execCodexSandbox)
    }

    private var codexExecDraftDirty: Bool {
        guard execDraftSeeded, selBackend == "codex", let base = execBase else { return false }
        return base.effectiveBackend != "codex"
            || execCodexModel != (base.codex?.model ?? execDefaults?.codex?.model ?? "")
            || execCodexEffort != (base.codex?.reasoningEffort ?? execDefaults?.codex?.reasoningEffort ?? "")
            || execCodexSandbox != (base.codex?.effectiveSandbox ?? execDefaults?.codex?.effectiveSandbox ?? "workspace-write")
    }

    private var execStatusText: String {
        let saved: String
        if let config = execConfig {
            saved = config.updatedAt == nil ? "已保存" : "已保存 · \(TimeFormat.fullString(config.updatedAt))"
        } else {
            saved = "当前：默认（未保存）"
        }
        return saved + (codexExecDraftDirty ? " · 有未保存改动" : "")
    }

    private var piDesktopDetectionText: String {
        guard selBackend == "pi_desktop" else { return "" }
        guard let saved = execConfig, let savedDesktop = saved.piDesktop else {
            return "检测对象：已保存配置；当前桌面配置尚未保存"
        }
        let draft = ExecPiDesktopConfig(
            connectionFile: emptyToNil(pdConnectionFile),
            providerId: emptyToNil(pdProviderId),
            modelId: emptyToNil(pdModelId),
            thinkingLevel: emptyToNil(pdThinkingLevel),
            permissionMode: emptyToNil(pdPermissionMode)
        )
        let source = saved.effectiveBackend == "pi_desktop"
            ? "检测对象：已保存配置"
            : "检测对象：已保存桌面配置；当前执行后端为 pi"
        return draft == savedDesktop
            ? source
            : "\(source)；当前有未保存草稿"
    }

    private func presetRowLabel(_ preset: ExecPreset) -> String {
        let name = preset.name ?? preset.id
        if let broken = preset.broken { return "\(name)（不可用：\(broken)）" }
        return name
    }

    private func execCheckName(_ name: String) -> String {
        switch name {
        case "pi_binary": return "pi 可执行"
        case "models": return "模型清单（models.json）"
        case "agent_preset": return "agent.md 预设"
        case "credential": return "凭据（pi auth check）"
        default: return name
        }
    }

    // MARK: Codex 规划配置（§4.4 / protocol §5.22.6）

    /// 「编辑 · 规划」面板正文（§4.10）：运行端选择 → 读取进度 → 错误横幅 →
    /// Codex 只读环境 + 两组草稿 / Plus 五字段块 → 方式；保存、取消在面板脚栏。
    /// 切换运行端只刷新只读能力与候选，不重载配置覆盖草稿。
    @ViewBuilder
    private var plannerSection: some View {
        Section {
            if model.plannerLoading && !plannerLoaded {
                HStack(spacing: Spacing.m) {
                    ProgressView()
                    Text("正在读取规划配置…")
                        .font(.kpBody)
                        .foregroundStyle(Color.kpSecondary)
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if let error = model.plannerError {
                // 读取失败：保留已有内容 + 错误原文 + 重试（§6）。
                HStack(spacing: Spacing.m) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.kpRed)
                        .accessibilityLabel("加载失败")
                    Text(error)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if model.plannerLoading {
                        ProgressView().controlSize(.small)
                    }
                    Button("重试") { Task { await loadPlanner() } }
                        .disabled(model.plannerLoading)
                        .accessibilityLabel("重新读取规划配置")
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if plannerLoaded {
                // §4.10：规划运行端（Codex / Pi-Desktop-Plus）。
                // §5.33：规划只保留 Codex 与 Pi-Desktop-Plus；Claude / Qoder 暂不启用。
                Picker("规划运行端", selection: $plannerBackend) {
                    Text("Codex CLI").tag("codex")
                    Text("Pi-Desktop-Plus（本机 MCP）").tag("pi_desktop")
                }
                .pickerStyle(.menu)
                .accessibilityLabel("规划运行端")
                .help("普通规划与评审修复规划的模型调用运行端；保存只影响之后创建的规划请求")
                roleLegacyNotice(plannerLegacyBackend, fallback: "Codex CLI")
                plannerMethodRow
            } else if !model.plannerLoading && model.plannerError == nil {
                Text("尚未读取规划配置")
                    .font(.kpBody)
                    .foregroundStyle(Color.kpSecondary)
            }
        } header: {
            Text("运行端")
        }
        if plannerLoaded {
            Section {
                if plannerBackend == "codex_desktop" {
                    desktopInheritedConfig
                } else if plannerBackend == "pi_desktop" {
                    plannerPlusBlock
                } else if plannerBackend == "qoder" {
                    QoderModelEditor(title: "Qoder 规划", modelId: $plannerQoderModel,
                                     effort: $plannerQoderEffort)
                    qoderModelHint
                    SettingsFieldRow("Qoder 就绪态", qoderReadinessText(model.plannerCapabilities?.backends?.qoder))
                } else if plannerBackend == "claude" {
                    cliModelEditor("Claude 规划", model: $plannerClaudeModel, effort: $plannerClaudeEffort,
                                   efforts: ["low", "medium", "high", "max"])
                    Text(model.plannerCapabilities?.backends?.claude?.readinessText ?? "Claude 就绪态未上报")
                        .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                } else {
                    plannerEnvironment(model.plannerCapabilities)
                    if model.magpieActive {
                        // §5.33：模型由 Magpie 决定；思考等级与默认规划方式仍是本机设置。
                        magpieTakeoverRows(role: "Codex CLI 规划",
                                           hint: "模型取 Magpie Agents 页所选；思考等级与默认规划方式仍按本机设置。")
                    }
                    plannerGroupEditor(title: "普通规划",
                                       model: $stdModel, effort: $stdEffort,
                                       managedByMagpie: model.magpieActive)
                    plannerGroupEditor(title: "评审修复规划",
                                       model: $fixModel, effort: $fixEffort,
                                       managedByMagpie: model.magpieActive)
                }
            } header: {
                Text("规划参数")
            } footer: {
                Text("仅影响新建规划请求；不修改 Codex / Claude / Qoder / Plus 全局配置；不显示凭据值。")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
            }
        }
    }

    /// §4.10 Plus 规划分支：五字段（权限固定 auto）+ 只读目录候选 +
    /// 运行端就绪态。工具权限需在 Plus 处理，调度台不代批。
    @ViewBuilder
    private var plannerPlusBlock: some View {
        let status = model.plannerCapabilities?.plusBackend
        SettingsFieldRow("Plus 就绪态", plannerPlusStatusText(status))
        if let detail = status?.detail ?? status?.reason,
           status?.available != true {
            Text(detail)
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        PlusRoleEditor(roleName: "规划",
                       fixedPermission: ExecPiDesktopConfig.fixedPlanPermission,
                       hasSavedDesktopConfig: model.plannerPlusConfig != nil,
                       modelSource: $plModelSource,
                       connectionFile: $plConnectionFile,
                       providerId: $plProviderId,
                       modelId: $plModelId,
                       thinkingLevel: $plThinkingLevel)
        Text("新规划权限固定 auto：工具执行无需逐次确认，可运行命令或修改规划工作目录中的文件。已有请求保留原权限快照。")
            .font(.kpLabel)
            .foregroundStyle(Color.kpSecondary)
            .fixedSize(horizontal: false, vertical: true)
        Text("Plus 分支只支持内置规划；Spec Planner 插件是 Codex 插件运行方式。")
            .font(.kpLabel)
            .foregroundStyle(Color.kpSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func plannerPlusStatusText(_ status: PlusBackendStatus?) -> String {
        guard let status else { return "核心未上报 Plus 规划就绪态" }
        switch status.available {
        case true: return status.detail ?? "本机配置与协议工具可用"
        case false: return "不可用：\(status.detail ?? status.reason ?? "原因未知")"
        default: return "就绪态未知"
        }
    }

    /// §5.33：规划 / 执行 / 评审共用的旧运行端提示（统一措辞与颜色）。
    @ViewBuilder
    private func roleLegacyNotice(_ legacy: String?, fallback: String) -> some View {
        if let legacy {
            Text("已保存的运行端「\(legacy)」已不在支持范围；保存后将切回 \(fallback)。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpOrange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// §5.33：Magpie 接管时的只读摘要（规划 / 执行 / 评审共用）。
    /// 接管生效后 KaneoPilot 不再保存这部分的模型与凭据，只显示接管结果。
    @ViewBuilder
    private func magpieTakeoverRows(role: String, hint: String) -> some View {
        let agent = model.magpieAgent
        let detail = [agent?.model, agent?.baseUrl]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        SettingsRow("Magpie 已接管 · \(role)",
                    detail: detail.isEmpty ? "接管状态由 magpie-agent 上报" : detail,
                    status: Color.kpGreen)
        SettingsFieldRow("配置来源", agent?.source ?? "Magpie Agents 页")
        SettingsFieldRow("网关 key",
                         agent?.hasKey == true ? "已注入子进程环境（不落盘）" : "回环网关，无需 key")
        Text(hint)
            .font(.kpLabel)
            .foregroundStyle(Color.kpSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 只读环境摘要：服务商 / CLI 版本 / 模型目录来源 / 认证状态（已登录 / 未登录）。
    /// caps 为 nil（仅 planner-capabilities 失败）时各行显示「未取得」。
    @ViewBuilder
    private func plannerEnvironment(_ caps: PlannerCapabilitiesResponse?) -> some View {
        let ready = caps?.auth?.ready == true
        let unready = caps?.auth?.ready == false
        let authText = ready ? "已登录" : (unready ? "未登录" : "未取得认证状态")
        SettingsRow(plannerReadinessTitle(caps, auth: authText),
                    detail: "服务商：\(plannerProviderText(caps)) · 模型目录：\(plannerCatalogText(caps))",
                    status: ready ? Color.kpGreen : (unready ? Color.kpRed : Color.kpGray))
        DisclosureGroup("详情", isExpanded: $plannerDetailOpen) {
            SettingsFieldRow("服务商", plannerProviderText(caps))
            SettingsFieldRow("Codex CLI", plannerCodexText(caps))
            SettingsFieldRow("模型目录", plannerCatalogText(caps))
            LabeledContent {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Image(systemName: caps?.auth?.ready == true
                          ? "checkmark.circle.fill"
                          : (caps?.auth?.ready == false
                             ? "xmark.circle.fill" : "questionmark.circle"))
                        .foregroundStyle(caps?.auth?.ready == true
                                         ? Color.kpGreen
                                         : (caps?.auth?.ready == false
                                            ? Color.kpRed : Color.kpSecondary))
                        .accessibilityLabel(caps?.auth?.ready == true
                                            ? "已登录"
                                            : (caps?.auth?.ready == false
                                               ? "未登录" : "认证状态未知"))
                    Text(caps?.auth?.detail ?? "未取得认证状态")
                        .font(.kpBody)
                        .textSelection(.enabled)
                }
            } label: {
                Text("认证")
                    .font(.kpBody)
            }
            .frame(minHeight: 24)
            .accessibilityElement(children: .combine)
        }
        .onChange(of: !ready, initial: true) { _, open in
            if open {
                if !plannerDetailAutoOpened {
                    plannerDetailOpen = true
                    plannerDetailAutoOpened = true
                }
            } else {
                plannerDetailAutoOpened = false
            }
        }
    }

    /// 就绪状态行标题：Codex CLI 版本加认证结论；版本未上报时省略版本。
    private func plannerReadinessTitle(_ caps: PlannerCapabilitiesResponse?, auth: String) -> String {
        guard let version = caps?.codex?.version, !version.isEmpty else { return "Codex CLI · \(auth)" }
        return "Codex CLI \(version) · \(auth)"
    }

    /// 单组草稿：模型从目录选择，保留目录外的当前值；主动选择才联动思考等级。
    private func plannerGroupEditor(title: String,
                                    model: Binding<String>,
                                    effort: Binding<String>,
                                    managedByMagpie: Bool = false) -> some View {
        let models = (self.model.plannerCapabilities?.models ?? [])
            .filter { !($0.id ?? "").isEmpty }
        let efforts = plannerPickerEfforts(for: model.wrappedValue,
                                           current: effort.wrappedValue)
        let modelSelection = Binding<String>(
            get: { model.wrappedValue },
            set: { value in
                model.wrappedValue = value
                let supported = plannerEffortOptions(for: value)
                if let first = supported.first, !supported.contains(effort.wrappedValue) {
                    effort.wrappedValue = first
                }
            })
        return LabeledContent {
            HStack(spacing: Spacing.s) {
                if !managedByMagpie {
                    Picker("模型", selection: modelSelection) {
                        if !models.contains(where: { $0.id == model.wrappedValue }) {
                            Text(model.wrappedValue.isEmpty ? "请选择模型" : model.wrappedValue)
                                .tag(model.wrappedValue)
                                .disabled(model.wrappedValue.isEmpty)
                        }
                        ForEach(models) { item in
                            if let id = item.id {
                                Text(item.name ?? id).tag(id)
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .font(.kpBody)
                    .frame(minWidth: 150, maxWidth: 220)
                    .disabled(models.isEmpty)
                    .accessibilityLabel("\(title)模型")
                }
                if !efforts.isEmpty {
                    Picker("思考等级", selection: effort) {
                        ForEach(efforts, id: \.self) { value in
                            Text(value).tag(value)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("\(title)思考等级")
                } else {
                    TextField("思考等级", text: effort)
                        .labelsHidden()
                        .font(.kpBody)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 96)
                        .accessibilityLabel("\(title)思考等级")
                }
                if let hint = plannerModelHint(for: model.wrappedValue) {
                    Text(hint)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .lineLimit(1)
                }
            }
        } label: {
            SettingsRowLabel(title: title,
                             detail: managedByMagpie
                                ? "模型由 Magpie 接管；思考等级仍按本机设置"
                                : (models.isEmpty ? "暂无模型目录，保留当前模型"
                                   : (efforts.isEmpty ? "能力未验证：思考等级按原样提交" : nil)))
        }
    }
    /// v3 §5.23.2 + v4 §5.24.3：默认规划方式预选（default_method）与
    /// planner_methods 可用性。Plus 运行端只支持内置规划：spec_plan 禁用
    /// 并写明原因（spec_plan 是 Codex 插件运行方式）。
    @ViewBuilder
    private var plannerMethodRow: some View {
        let desktopSelected = plannerBackend == "codex_desktop"
        let builtinOnly = plannerBackend != "codex" && !desktopSelected
        let spec = model.plannerCapabilities?.specPlanMethod
        let specDisabled = builtinOnly || (!desktopSelected && spec?.available == false)
        Picker("默认规划方式", selection: $selDefaultMethod) {
            Text("内置规划").tag("builtin")
            Text("Spec Planner 插件").tag("spec_plan")
                .disabled(specDisabled)
        }
        .pickerStyle(.menu)
        .accessibilityLabel("默认规划方式")
        .help(builtinOnly
              ? "当前运行端仅支持内置规划"
              : "规划面板的默认预选；每个规划请求在提交时固化所选方式")
        if builtinOnly {
            Text("当前运行端只支持内置规划：Spec Planner 是 Codex 插件运行方式，"
                 + "仅在 Codex 下运行。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if selDefaultMethod == "spec_plan" {
                SettingsNotice(text: "已保存的默认方式是 Spec Planner（Codex）；当前运行端下" + "请把默认方式改为内置规划后保存。", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if !desktopSelected, spec?.available == false, let reason = spec?.reason {
            Text("Spec Planner 插件不可用：\(reason)")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if desktopSelected && selDefaultMethod == "spec_plan" {
            Text("Desktop 领取后使用施工规划技能；请确保对应会话/自动任务可使用该技能。")
                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !builtinOnly && selDefaultMethod == "spec_plan" {
            SettingsNotice(text: "该方式经 Codex 插件技能执行，可能加载本机用户配置中的" + "其他能力（MCP/规则）；不使用隔离用户配置的只读内置链路。", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !desktopSelected && model.plannerConfig?.supportsDefaultMethod != true {
            Text("default_method 由核心版本决定是否持久化；"
                 + "未保存时仍可在规划面板逐批选择。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
        }
    }


    /// 读取 + 播种草稿（重新读取会以生效值覆盖草稿）。
    private func loadPlanner() async {
        await model.refreshPlannerConfig()
        if model.plannerError == nil {
            seedPlannerDrafts()
            plannerLoaded = true
        }
    }

    /// 播种草稿（仅初次读取 / 显式「重新读取」时调用）：
    /// Codex 两组 + default_method + 规划运行端 + Plus 五字段。
    /// 切换运行端**不**调用本方法（§4.10：不重载配置覆盖草稿）。
    private func seedPlannerDrafts() {
        stdModel = model.plannerEffective("standard")?.plannerModel ?? ""
        stdEffort = model.plannerEffective("standard")?.reasoningEffort ?? ""
        fixModel = model.plannerEffective("review_fix")?.plannerModel ?? ""
        fixEffort = model.plannerEffective("review_fix")?.reasoningEffort ?? ""
        selDefaultMethod = model.plannerConfig?.effectiveDefaultMethod
            ?? "builtin"
        // §5.33：Claude / Qoder 暂不启用——读到旧值时回落到默认并提示。
        let savedPlannerBackend = model.plannerConfig?.config?.effectiveBackend
            ?? RoleBackends.plannerDefault
        if RoleBackends.planner.contains(savedPlannerBackend) {
            plannerBackend = savedPlannerBackend
            plannerLegacyBackend = nil
        } else {
            plannerBackend = RoleBackends.plannerDefault
            plannerLegacyBackend = savedPlannerBackend
        }
        plannerClaudeModel = model.plannerConfig?.config?.claude?.model ?? "sonnet"
        plannerClaudeEffort = model.plannerConfig?.config?.claude?.effort ?? "high"
        plannerQoderModel = model.plannerConfig?.config?.qoder?.model ?? "auto"
        plannerQoderEffort = model.plannerConfig?.config?.qoder?.reasoningEffort ?? "inherit"
        let plus = model.plannerPlusConfig
        plModelSource = plus?.effectiveModelSource ?? "custom"
        plConnectionFile = plus?.connectionFile ?? ""
        plProviderId = plus?.providerId ?? ""
        plModelId = plus?.modelId ?? ""
        plThinkingLevel = plus?.thinkingLevel ?? ""
    }

    /// Plus 规划五字段草稿（§5.24.4：plan 角色固定 auto）。
    private var plannerPlusDraft: ExecPiDesktopConfig {
        // kp-mag06：inherit 只保存连接文件与固定权限，模型字段留空。
        let inherit = plModelSource == "inherit"
        return ExecPiDesktopConfig(
            modelSource: plModelSource,
            connectionFile: emptyToNil(plConnectionFile),
            providerId: inherit ? nil : emptyToNil(plProviderId),
            modelId: inherit ? nil : emptyToNil(plModelId),
            thinkingLevel: inherit ? nil : emptyToNil(plThinkingLevel),
            permissionMode: ExecPiDesktopConfig.fixedPlanPermission)
    }

    /// 保存禁用原因：Plus 分支五字段结构 + 核心固定约定
    /// （connection_file 必须绝对路径；backend=pi_desktop 时 default_method
    /// 必须是 builtin——核心会拒绝 spec_plan，不静默改写用户选择）。
    private var plannerSaveIssue: String? {
        if plannerBackend == "qoder" {
            if let issue = CLIModelConfig.qoderIssue(model: plannerQoderModel, reasoningEffort: plannerQoderEffort) { return issue }
            if selDefaultMethod != "builtin" { return "Qoder 仅支持内置规划，请调整默认规划方式。" }
            return nil
        }
        if plannerBackend == "claude" {
            if emptyToNil(plannerClaudeModel) == nil { return "Claude 模型不能为空" }
            if selDefaultMethod != "builtin" { return "Claude 仅支持内置规划，请调整默认规划方式。" }
            return nil
        }
        guard plannerBackend == "pi_desktop" else { return nil }
        if selDefaultMethod == "spec_plan" {
            return "Plus 计划分支不支持 default_method=spec_plan："
                + "请先把「默认规划方式」改为内置规划再保存"
        }
        if let path = emptyToNil(plConnectionFile) {
            if !path.hasPrefix("/") { return "Plus 连接文件必须是绝对路径" }
        }
        if plModelSource == "custom" {
            if emptyToNil(plProviderId) == nil { return "Plus 服务商不能为空" }
            if emptyToNil(plModelId) == nil { return "Plus 模型不能为空" }
            if emptyToNil(plThinkingLevel) == nil { return "Plus 思考等级不能为空" }
        }
        return nil
    }

    /// 保存：按所选运行端提交（Codex 两组 + default_method / Plus 五字段）；
    /// 成功返回 true（面板随之关闭）；失败保留草稿，核心 error 原文放进面板脚栏，返回 false。
    private func savePlanner() async -> Bool {
        let error = await model.savePlannerConfig(
            backend: plannerBackend,
            standard: PlannerGroupConfig(plannerModel: stdModel,
                                         reasoningEffort: stdEffort),
            reviewFix: PlannerGroupConfig(plannerModel: fixModel,
                                          reasoningEffort: fixEffort),
            defaultMethod: selDefaultMethod,
            piDesktop: plannerBackend == "pi_desktop" ? plannerPlusDraft : nil,
            claude: plannerBackend == "claude" ? CLIModelConfig(model: plannerClaudeModel, effort: plannerClaudeEffort, plannerModel: nil, reasoningEffort: nil) : nil,
            qoder: plannerBackend == "qoder" ? CLIModelConfig(model: plannerQoderModel, effort: nil, plannerModel: nil, reasoningEffort: plannerQoderEffort) : nil)
        plannerSaveError = error
        return error == nil
    }

    /// 模型提示：目录中已登记 → 显示名 + 已知思考等级；已验证但未登记 → 不在清单。
    private func plannerModelHint(for modelID: String) -> String? {
        guard !modelID.isEmpty else { return nil }
        guard let caps = model.plannerCapabilities else { return nil }
        if let name = caps.modelName(for: modelID) {
            let efforts = caps.efforts(for: modelID) ?? []
            return efforts.isEmpty ? name : "\(name)（\(efforts.joined(separator: "/")))"
        }
        return caps.modelsVerified == true ? "不在模型目录中" : nil
    }

    /// 思考等级选项：仅当该模型在已验证目录中登记 reasoning_efforts 时非空；
    /// 当前值不在列表时追加（自定义值仍可保存，由核心校验）。
    private func plannerEffortOptions(for modelID: String) -> [String] {
        guard let caps = model.plannerCapabilities,
              caps.modelsVerified == true,
              let efforts = caps.efforts(for: modelID),
              !efforts.isEmpty else { return [] }
        return efforts
    }

    /// 当前草稿的思考等级（供 Picker 列表补当前值用；modelID → 当前 effort）。
    private func plannerPickerEfforts(for modelID: String, current: String) -> [String] {
        var efforts = plannerEffortOptions(for: modelID)
        guard !efforts.isEmpty else { return [] }
        if !current.isEmpty && !efforts.contains(current) {
            efforts.append(current)
        }
        return efforts
    }

    private func plannerProviderText(_ caps: PlannerCapabilitiesResponse?) -> String {
        guard let caps else { return "未取得能力信息" }
        guard let provider = caps.provider else { return "默认认证路径" }
        var parts: [String] = []
        if let name = provider.name, !name.isEmpty { parts.append(name) }
        if let pid = provider.providerId, !pid.isEmpty { parts.append(pid) }
        if let url = provider.baseUrl, !url.isEmpty { parts.append(url) }
        if let api = provider.wireApi, !api.isEmpty { parts.append(api) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func plannerCodexText(_ caps: PlannerCapabilitiesResponse?) -> String {
        guard let caps else { return "未取得能力信息" }
        return "\(caps.codex?.path ?? "未找到")（\(caps.codex?.version ?? "未知")）"
    }

    private func plannerCatalogText(_ caps: PlannerCapabilitiesResponse?) -> String {
        guard let caps else { return "未取得能力信息" }
        guard let source = caps.modelsSource, !source.isEmpty else { return "无" }
        var text = URL(fileURLWithPath: source).lastPathComponent
        if caps.modelsVerified != true { text += "（未验证）" }
        return text
    }

    private var plannerSavedText: String {
        guard model.plannerConfig?.config != nil,
              let updatedAt = model.plannerConfig?.updatedAt else {
            return "当前：默认（未保存）"
        }
        return "已保存 · \(TimeFormat.fullString(updatedAt))"
    }

    // MARK: Review 环境（v3 §5.23.4 + v4 §5.24.1：get/set-review-config）

    /// §4.10：Review 运行端（pi|pi_desktop）。
    /// pi 分支保留 inherit/custom；Plus 分支复用目录候选并固定 `auto`，
    /// 不混用任务执行的 `agent_preset`。保存只影响新建 Review 请求。
    @ViewBuilder
    private var reviewSection: some View {
        Section {
            if reviewLoading && !reviewLoaded {
                HStack(spacing: Spacing.m) {
                    ProgressView()
                    Text("正在读取 Review 配置…")
                        .font(.kpBody)
                        .foregroundStyle(Color.kpSecondary)
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if let error = reviewError {
                // 读取失败：保留已有内容 + 错误原文 + 重试（§6）。
                HStack(spacing: Spacing.m) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.kpRed)
                        .accessibilityLabel("加载失败")
                    Text(error)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if reviewLoading {
                        ProgressView().controlSize(.small)
                    }
                    Button("重试") { Task { await loadReview() } }
                        .disabled(reviewLoading)
                        .accessibilityLabel("重新读取 Review 配置")
                }
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
            }
            if reviewLoaded {
                // §5.33：Review 只保留 Pi CLI / Codex / Pi-Desktop-Plus（Claude、Qoder 暂不启用）。
                Picker("Review 运行端", selection: $reviewBackend) {
                    Text("Codex CLI").tag("codex")
                    Text("Pi-Desktop-Plus（本机 MCP）").tag("pi_desktop")
                }
                .pickerStyle(.menu)
                .accessibilityLabel("Review 运行端")
                .help("Review 控制端的模型来源；保存只影响新建 Review 请求")
                roleLegacyNotice(reviewLegacyBackend, fallback: "Codex CLI")
                // §5.24.2：review-capabilities 就绪态（与执行能力分开）。所选运行端一行
                // （圆点加一句），其余运行端的就绪态收进同一行的折叠。
                if reviewBackend != "codex_desktop" {
                    DisclosureGroup {
                        Text(reviewCapabilitiesText)
                            .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } label: {
                        HStack(spacing: Spacing.s) {
                            Circle().fill(reviewReadinessColor).frame(width: 8, height: 8)
                                .accessibilityHidden(true)
                            Text(reviewSelectedReadinessText)
                                .font(.kpBody)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Text("各运行端就绪态")
                                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        }
                    }
                }
            } else if !reviewLoading && reviewError == nil {
                Text("尚未读取 Review 配置")
                    .font(.kpBody)
                    .foregroundStyle(Color.kpSecondary)
            }
        } header: {
            Text("运行端")
        }
        if reviewLoaded {
            Section {
                if reviewBackend == "codex_desktop" {
                    desktopInheritedConfig
                } else if reviewBackend == "pi_desktop" {
                    PlusRoleEditor(
                        roleName: "Review",
                        fixedPermission: ExecPiDesktopConfig.fixedReviewPermission,
                        hasSavedDesktopConfig: reviewConfig?.piDesktop != nil,
                        modelSource: $rvModelSource,
                        connectionFile: $rvConnectionFile,
                        providerId: $rvProviderId,
                        modelId: $rvModelId,
                        thinkingLevel: $rvThinkingLevel)
                    Text("权限固定 auto：工具执行无需逐次确认；Review 审查并输出结论，"
                         + "不代批契约。已有轮次保留原权限快照。")
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if reviewBackend == "qoder" {
                    QoderModelEditor(title: "Qoder Review", modelId: $reviewQoderModel,
                                     effort: $reviewQoderEffort)
                    qoderModelHint
                    SettingsFieldRow("Qoder 就绪态", qoderReadinessText(model.reviewCapabilities?.qoder))
                } else if reviewBackend == "claude" {
                    cliModelEditor("Claude Review", model: $reviewClaudeModel, effort: $reviewClaudeEffort,
                                   efforts: ["low", "medium", "high", "max"])
                } else if reviewBackend == "codex" {
                    if model.magpieActive {
                        // §5.33：与规划同一套口径——模型由 Magpie 决定。
                        magpieTakeoverRows(role: "Codex CLI 评审",
                                           hint: "模型取 Magpie Agents 页所选；思考等级仍按本机设置。")
                    }
                    cliModelEditor("Codex Review", model: $reviewCodexModel, effort: $reviewCodexEffort,
                                   efforts: plannerEffortOptions(for: reviewCodexModel),
                                   models: model.plannerCapabilities?.models ?? [],
                                   managedByMagpie: model.magpieActive)
                } else {
                    LabeledContent {
                        Picker("Review 配置方式", selection: $selReviewMode) {
                            Text("继承本机 PI 默认").tag("inherit")
                            Text("自定义").tag("custom")
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Review 配置方式")
                    } label: {
                        SettingsRowLabel(
                            title: "Review 配置方式",
                            detail: selReviewMode == "inherit" ? "review 控制端继承本机 PI 默认会话配置。" : nil)
                    }
                    if selReviewMode != "inherit" {
                        reviewCustomEditors
                    }
                }
            } header: {
                Text("评审参数")
            } footer: {
                Text("仅影响新建 Review 请求（新控制轮），不改运行中进程。")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
            }
        }
    }

    /// 所选 Review 运行端的就绪圆点：可用绿、必需工具缺失橙、不可用红、未上报灰。
    private var reviewReadinessColor: Color {
        let caps = model.reviewCapabilities
        let status: PlusBackendStatus?
        switch reviewBackend {
        case "pi": status = caps?.pi
        case "pi_desktop": status = caps?.piDesktop
        case "claude": status = caps?.claude
        case "codex": status = caps?.codex
        case "qoder": status = caps?.qoder
        default: status = nil
        }
        guard let available = status?.available else { return Color.kpGray }
        if !available { return Color.kpRed }
        return status?.toolsOk == false ? Color.kpOrange : Color.kpGreen
    }

    /// 所选 Review 运行端的就绪态（五项原句收进「各运行端就绪态」）。
    private var reviewSelectedReadinessText: String {
        guard let caps = model.reviewCapabilities else { return reviewCapabilitiesText }
        switch reviewBackend {
        case "pi": return "Pi CLI：\(caps.pi?.readinessText ?? "未上报")"
        case "pi_desktop": return "Plus：\(caps.piDesktop?.readinessText ?? "未上报")"
        case "claude": return "Claude：\(caps.claude?.readinessText ?? "未上报")"
        case "codex": return "Codex：\(caps.codex?.readinessText ?? "未上报")"
        case "qoder": return "Qoder：\(qoderReadinessText(caps.qoder))"
        default: return reviewCapabilitiesText
        }
    }

    /// §5.24.2 review-capabilities 两分支摘要。
    private var reviewCapabilitiesText: String {
        if let caps = model.reviewCapabilities {
            let pi = caps.pi?.readinessText ?? "未上报"
            let plus = caps.piDesktop?.readinessText ?? "未上报"
            return "Pi CLI：\(pi)；Plus：\(plus)；Claude：\(caps.claude?.readinessText ?? "未上报")；Codex：\(caps.codex?.readinessText ?? "未上报")；Qoder：\(qoderReadinessText(caps.qoder))"
        }
        if let error = model.reviewCapabilitiesError {
            return "review-capabilities 读取失败：\(error)"
        }
        return model.reviewCapabilitiesLoading
            ? "正在读取 review-capabilities…"
            : "核心未上报 review-capabilities"
    }

    /// custom 分支草稿编辑：选项取自 exec-capabilities（PI 目录）；
    /// 能力未加载时回落文本输入，由核心校验组合。
    @ViewBuilder
    private var reviewCustomEditors: some View {
        if let caps = execCaps {
            Picker("服务商", selection: Binding(
                get: { selReviewProvider },
                set: { value in
                    let previous = selReviewProvider
                    selReviewProvider = value
                    if previous != "" { reconcileReviewProvider(caps, value) }
                }
            )) {
                ForEach(caps.providers ?? []) { provider in
                    Text(provider.displayName ?? provider.id).tag(provider.id)
                }
            }
            .accessibilityLabel("Review Provider")
            Picker("模型", selection: Binding(
                get: { selReviewModel },
                set: { value in
                    let previous = selReviewModel
                    selReviewModel = value
                    if previous != "" { reconcileReviewEffort(caps) }
                }
            )) {
                ForEach(reviewModels(caps)) { spec in
                    Text(spec.name ?? spec.id).tag(spec.id)
                }
            }
            .accessibilityLabel("Review 模型")
            Picker("思考等级", selection: $selReviewEffort) {
                ForEach(reviewEfforts(caps), id: \.self) { effort in
                    Text(effort).tag(effort)
                }
            }
            .accessibilityLabel("Review 思考等级")
        } else {
            TextField("服务商", text: $selReviewProvider)
                .font(.kpBody).textFieldStyle(.roundedBorder)
            TextField("模型", text: $selReviewModel)
                .font(.kpBody).textFieldStyle(.roundedBorder)
            TextField("reasoning_effort", text: $selReviewEffort)
                .font(.kpBody).textFieldStyle(.roundedBorder)
            Text("执行能力未加载：三字段按原样提交，组合由核心校验。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
        }
    }

    /// 保存禁用原因（§5.24.1）：由运行端分支决定校验对象。
    /// pi → mode 与 custom 三元组；pi_desktop → 五字段（权限固定 auto）。
    private var reviewIssue: String? {
        if reviewBackend == "codex_desktop" { return nil }
        // §5.33：Magpie 接管时 Codex Review 的模型不由本机决定。
        if model.magpieActive && reviewBackend == "codex" { return nil }
        if reviewBackend == "qoder" { return CLIModelConfig.qoderIssue(model: reviewQoderModel, reasoningEffort: reviewQoderEffort) }
        if reviewBackend == "claude" { return emptyToNil(reviewClaudeModel) == nil ? "Claude 模型不能为空" : nil }
        if reviewBackend == "codex" { return emptyToNil(reviewCodexModel) == nil ? "Codex 模型不能为空" : nil }
        if reviewBackend == "pi_desktop" {
            if let path = emptyToNil(rvConnectionFile) {
                if !path.hasPrefix("/") {
                    return "Plus 连接文件必须是绝对路径"
                }
            }
            if rvModelSource == "custom" {
                if emptyToNil(rvProviderId) == nil { return "Plus 服务商不能为空" }
                if emptyToNil(rvModelId) == nil { return "Plus 模型不能为空" }
                if emptyToNil(rvThinkingLevel) == nil {
                    return "Plus 思考等级不能为空"
                }
            }
            return nil
        }
        guard selReviewMode == "custom" else { return nil }
        if emptyToNil(selReviewProvider) == nil { return "provider 不能为空" }
        if emptyToNil(selReviewModel) == nil { return "model 不能为空" }
        if emptyToNil(selReviewEffort) == nil {
            return "reasoning_effort 不能为空"
        }
        return nil
    }

    /// 当前生效来源（已保存值优先）：Plus 五字段 / custom 三元组 / inherit。
    private var reviewEffectiveText: String {
        let config = reviewConfig ?? reviewDefaults
        if config?.effectiveBackend == "codex_desktop" {
            return "Codex Desktop（继承 Desktop 会话/自动任务）"
        }
        if config?.effectiveBackend == "qoder" {
            return "Qoder CLI（\(config?.qoder?.model ?? "auto") / \(config?.qoder?.reasoningEffort ?? "inherit")）"
        }
        if config?.effectiveBackend == "claude" {
            return "Claude（\(config?.claude?.model ?? "?") / \(config?.claude?.effort ?? "?")）"
        }
        if config?.effectiveBackend == "codex" {
            return "Codex（\(config?.codex?.model ?? config?.codex?.plannerModel ?? "?") / \(config?.codex?.reasoningEffort ?? "?")）"
        }
        if config?.effectiveBackend == "pi_desktop" {
            let src = config?.piDesktop?.effectiveModelSource ?? "custom"
            let permission = config?.piDesktop?.permissionMode ?? ExecPiDesktopConfig.fixedReviewPermission
            if src == "inherit" {
                return "Pi-Desktop-Plus（跟随 Plus 默认配置，权限 \(permission)）"
            }
            let provider = config?.piDesktop?.providerId ?? "?"
            let modelName = config?.piDesktop?.modelId ?? "?"
            let level = config?.piDesktop?.thinkingLevel ?? "?"
            return "Pi-Desktop-Plus（\(provider)/\(modelName)/\(level)，权限 \(permission)）"
        }
        if config?.effectiveMode == "custom" {
            let provider = config?.provider ?? "?"
            let modelName = config?.model ?? "?"
            let effort = config?.reasoningEffort ?? "?"
            return "Pi CLI · custom（\(provider)/\(modelName)/\(effort)）"
        }
        return "Pi CLI · inherit（本机 PI 默认）"
    }

    private func loadReview() async {
        reviewGeneration += 1
        let generation = reviewGeneration
        reviewLoading = true
        defer { if generation == reviewGeneration { reviewLoading = false } }
        do {
            let response = try await model.client.run(
                "get-review-config", as: GetReviewConfigResponse.self)
            guard generation == reviewGeneration else { return }
            reviewConfig = response.config
            reviewDefaults = response.defaults
            seedReviewDrafts()
            reviewError = nil
            reviewLoaded = true
        } catch {
            guard generation == reviewGeneration else { return }
            reviewError = error.coreMessage  // 保留已有内容，不清空
        }
        Task { await model.refreshReviewCapabilities() }
        // §5.33：Review 面板同样需要接管状态（Codex Review 只显示接管结果）。
        Task { await model.loadMagpieAgent() }
    }

    /// 以已保存配置（从未保存则用默认）播种 Review 草稿；不发请求。读取成功与面板「取消」共用。
    private func seedReviewDrafts() {
        let config = reviewConfig ?? reviewDefaults
        selReviewMode = config?.effectiveMode ?? "inherit"
        selReviewProvider = config?.provider ?? ""
        selReviewModel = config?.model ?? ""
        selReviewEffort = config?.reasoningEffort ?? ""
        // §5.24.1：Review 运行端与 Plus 五字段草稿（打开面板时的读取与取消才覆盖）。
        // §5.33：Review 只保留 Pi CLI / Codex / Pi-Desktop-Plus；Claude、Qoder 暂不启用。
        // 只在确实保存过旧值时提示；从未保存过则直接落新默认 Codex CLI。
        if let savedReviewBackend = reviewConfig?.effectiveBackend {
            if RoleBackends.review.contains(savedReviewBackend) {
                reviewBackend = savedReviewBackend
                reviewLegacyBackend = nil
            } else {
                reviewBackend = RoleBackends.reviewDefault
                reviewLegacyBackend = savedReviewBackend
            }
        } else {
            reviewBackend = RoleBackends.reviewDefault
            reviewLegacyBackend = nil
        }
        reviewClaudeModel = config?.claude?.model ?? "sonnet"
        reviewClaudeEffort = config?.claude?.effort ?? "high"
        reviewCodexModel = config?.codex?.model ?? config?.codex?.plannerModel ?? ""
        reviewCodexEffort = config?.codex?.reasoningEffort ?? "high"
        reviewQoderModel = config?.qoder?.model ?? "auto"
        reviewQoderEffort = config?.qoder?.reasoningEffort ?? "inherit"
        rvModelSource = config?.piDesktop?.effectiveModelSource ?? "custom"
        rvConnectionFile = config?.piDesktop?.connectionFile ?? ""
        rvProviderId = config?.piDesktop?.providerId ?? ""
        rvModelId = config?.piDesktop?.modelId ?? ""
        rvThinkingLevel = config?.piDesktop?.thinkingLevel ?? ""
    }

    /// Review Plus 五字段草稿（§5.24.5：plan 模式 + 固定 auto）。
    private var reviewPlusDraft: ExecPiDesktopConfig {
        // kp-mag06：inherit 只保存连接文件与固定权限，模型字段留空。
        let inherit = rvModelSource == "inherit"
        return ExecPiDesktopConfig(
            modelSource: rvModelSource,
            connectionFile: emptyToNil(rvConnectionFile),
            providerId: inherit ? nil : emptyToNil(rvProviderId),
            modelId: inherit ? nil : emptyToNil(rvModelId),
            thinkingLevel: inherit ? nil : emptyToNil(rvThinkingLevel),
            permissionMode: ExecPiDesktopConfig.fixedReviewPermission)
    }

    /// 保存：按所选运行端提交；成功返回 true（面板随之关闭）；失败保留草稿，
    /// 核心 error 原文放进面板脚栏，返回 false。
    private func saveReview() async -> Bool {
        guard reviewIssue == nil else { return false }
        reviewSaving = true
        defer { reviewSaving = false }
        var payload: [String: Any] = ["backend": reviewBackend]
        if reviewBackend == "pi_desktop" {
            payload["pi_desktop"] = reviewPlusDraft.fields
        } else if reviewBackend == "claude" {
            payload["claude"] = ["model": reviewClaudeModel, "effort": reviewClaudeEffort]
        } else if reviewBackend == "qoder" {
            payload["qoder"] = ["model": reviewQoderModel, "reasoning_effort": reviewQoderEffort]
        } else if reviewBackend == "codex" {
            payload["codex"] = ["model": reviewCodexModel, "reasoning_effort": reviewCodexEffort]
        } else if reviewBackend != "codex_desktop" {
            payload["mode"] = selReviewMode
            if selReviewMode == "custom" {
                payload["provider"] = emptyToNil(selReviewProvider) ?? ""
                payload["model"] = emptyToNil(selReviewModel) ?? ""
                payload["reasoning_effort"] = emptyToNil(selReviewEffort) ?? ""
            }
        }
        do {
            let response = try await model.client.run(
                "set-review-config", payload: payload,
                as: GetReviewConfigResponse.self)
            reviewConfig = response.config ?? reviewConfig
            reviewDefaults = response.defaults ?? reviewDefaults
            reviewSaveError = nil
            model.showToast("已保存 Review 配置（仅影响新建 Review 请求）")
            Task { await model.refreshReviewCapabilities() }
            return true
        } catch {
            reviewSaveError = error.coreMessage  // 草稿保留，面板不关
            return false
        }
    }

    private func reviewModels(_ caps: ExecCapabilitiesResponse) -> [ExecModel] {
        (caps.providers?.first(where: { $0.id == selReviewProvider })?.models)
            ?? []
    }

    private func reviewEfforts(_ caps: ExecCapabilitiesResponse) -> [String] {
        caps.efforts(provider: selReviewProvider, model: selReviewModel)
    }

    private func reconcileReviewProvider(
        _ caps: ExecCapabilitiesResponse, _ provider: String
    ) {
        guard let spec = caps.providers?.first(where: { $0.id == provider })
        else { return }
        if !(spec.models ?? []).contains(where: { $0.id == selReviewModel }) {
            selReviewModel = spec.models?.first?.id ?? ""
            selReviewEffort = caps.efforts(
                provider: provider, model: selReviewModel).first ?? ""
        } else {
            reconcileReviewEffort(caps)
        }
    }

    private func reconcileReviewEffort(_ caps: ExecCapabilitiesResponse) {
        let efforts = caps.efforts(
            provider: selReviewProvider, model: selReviewModel)
        if !efforts.contains(selReviewEffort) {
            selReviewEffort = efforts.first ?? ""
        }
    }

    private enum AdvancedGroup: String, CaseIterable {
        case updates = "软件更新"
        case scheduler = "后台与引擎"
        case worktrees = "工作树"
        case manualTrack = "手动开发"
        case diagnostics = "诊断与数据"
    }

    private var advancedPage: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Spacing.l) {
                    Image(systemName: "arrow.down.to.line")
                        .foregroundStyle(Color.kpSecondary).accessibilityHidden(true)
                    ForEach(AdvancedGroup.allCases, id: \.self) { group in
                        Button(group.rawValue) { proxy.scrollTo(group, anchor: .top) }
                            .accessibilityLabel("前往" + group.rawValue)
                    }
                }
                .font(.kpLabel)
                .buttonStyle(.link)
                .padding(.horizontal, Spacing.l)
                .padding(.bottom, Spacing.s)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.xl) {
                        SettingsPanel(AdvancedGroup.updates.rawValue, systemImage: "arrow.down.app") {
                            SoftwareUpdateSection()
                        }
                        .id(AdvancedGroup.updates)
                        schedulerSection.id(AdvancedGroup.scheduler)
                        worktreeSection.id(AdvancedGroup.worktrees)
                        SettingsPanel(AdvancedGroup.manualTrack.rawValue, systemImage: "hammer") {
                            ManualTrackSettingsRows()
                        }
                        .id(AdvancedGroup.manualTrack)
                        diagnosticsDataSection.id(AdvancedGroup.diagnostics)
                    }
                    .padding(Spacing.l)
                }
            }
        }
    }

    // MARK: 执行端调度（§5.19，v1.6：App 内置调度器）

    private var schedulerSection: some View {
        let headline = model.executorScheduler?.automationHeadline
        return SettingsPanel(AdvancedGroup.scheduler.rawValue, systemImage: "gearshape.2") {
            Toggle(isOn: Binding(get: { model.loginItemEnabled }, set: { model.setLoginItemEnabled($0) })) {
                SettingsRowLabel(title: "开机启动 KaneoPilot")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.loginItemNeedsApproval {
                Label {
                    Text("请到系统设置 → 通用 → 登录项，批准 KaneoPilot 后台运行。")
                        .font(.kpLabel).foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.kpOrange)
                }
            }
            ListRule()
            Toggle(isOn: $executorEnabled) {
                SettingsRowLabel(
                    title: "启用本机引擎",
                    detail: "App 监督自动调度引擎，按各项目的自动处理策略推进任务。关闭窗口后仍在菜单栏运行；退出 App 后停止。")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: executorEnabled) { _, value in model.executorScheduler?.setEnabled(value) }
            // 步进后 0.6 秒内无新操作才提交（commitMaxActiveTasks）；没有单独的保存按钮。
            LabeledContent {
                Stepper(value: $maxActiveTasks, in: 1...5) {
                    Text("\(maxActiveTasks)").font(.kpBody).monospacedDigit()
                }
                .accessibilityLabel("全局在途上限")
                .accessibilityValue("\(maxActiveTasks)")
                .disabled(!backgroundSeeded)
                .onChange(of: maxActiveTasks) { _, value in scheduleMaxActiveCommit(value) }
            } label: {
                SettingsRowLabel(title: "全局在途上限", detail: "同时推进的任务数上限（1–5）；步进后即时生效。")
            }
            if let error = maxActiveError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // kp-rt01：评审单轮上限。评审超时按失败转人工，重试从零重跑，
            // 所以只放宽单轮预算；未设置时跟随执行端上限（缺省 30 分钟）。
            LabeledContent {
                Stepper(value: $reviewTimeoutMinutes, in: 5...240, step: 5) {
                    Text("\(reviewTimeoutMinutes) 分钟").font(.kpBody).monospacedDigit()
                }
                .accessibilityLabel("评审单轮上限")
                .accessibilityValue("\(reviewTimeoutMinutes) 分钟")
                .disabled(!reviewTimeoutSeeded)
                .onChange(of: reviewTimeoutMinutes) { _, value in scheduleReviewTimeoutCommit(value) }
            } label: {
                SettingsRowLabel(title: "评审单轮上限", detail: reviewTimeoutDetail)
            }
            if let error = reviewTimeoutError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ListRule()
            // 状态行：状态词与侧栏、菜单栏同源；说明是最近一次接收的摘要，「检查状态」在右。
            SettingsRow(headline?.text ?? "尚未读取引擎状态", detail: intakeSummaryText,
                        status: headline?.tone.color ?? Color.kpGray) {
                Button("检查状态") { model.runIntakeNow() }
                    .disabled(!model.coreFound)
            }
            if let intake = executorStatus?.automation?.lastIntake {
                let projects = intake.projects ?? []
                DisclosureGroup(isExpanded: $intakeDetailOpen) {
                    Text("查看最近一次从 Kaneo To Do 接收任务的结果，以及任务被跳过的原因。")
                        .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(projects.enumerated()), id: \.offset) { _, project in
                        DisclosureGroup(intakeProjectTitle(project)) {
                            if let projectId = project.projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !projectId.isEmpty {
                                Text("项目 ID：\(projectId)")
                                    .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                                    .textSelection(.enabled)
                            }
                            ForEach(Array((project.preflight ?? []).enumerated()), id: \.offset) { _, issue in
                                Label {
                                    Text(issue.message).font(.kpLabel).foregroundStyle(Color.primary)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.kpOrange)
                                }
                            }
                            ForEach(Array((project.skipped ?? []).enumerated()), id: \.offset) { _, skipped in
                                LabeledContent {
                                    Label {
                                        Text(skipped.reason ?? "—")
                                            .font(.kpBody)
                                            .foregroundStyle(Color.primary)
                                            .textSelection(.enabled)
                                    } icon: {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(Color.kpOrange)
                                    }
                                } label: {
                                    Text(skipped.taskId ?? "跳过")
                                        .font(.kpBody)
                                }
                            }
                        }
                    }
                } label: {
                    SettingsDisclosureLabel("自动接收记录", summary: "\(projects.count) 个项目" + (intakeIssueCount > 0 ? " · \(intakeIssueCount) 项异常" : ""))
                }
            }
            SettingsRow("通知", detail: "通知使用与总览、菜单栏相同的收件箱；仅在新增需要你处理的事项时提醒。") {
                Button("允许需要你通知") { model.executorScheduler?.requestNotifications() }
            }
        }
    }

    /// 状态行说明：最近一次接收的时间、项目数、接收数与错误数；尚无记录时写明。
    private var intakeSummaryText: String {
        guard let intake = executorStatus?.automation?.lastIntake else { return "尚无接收记录" }
        let projects = intake.projects ?? []
        let adopted = projects.reduce(0) { $0 + ($1.adopted?.count ?? 0) }
        return "上次接收 \(TimeFormat.fullString(intake.finishedAt ?? intake.startedAt)) · \(projects.count) 个项目 · 接收 \(adopted) 个 · 错误 \(intake.errors?.count ?? 0) 个"
    }

    /// 优先使用接收记录的项目名；旧核心兼容已加载任务，不新增读取。
    private func intakeProjectTitle(_ project: AutomationIntakeProject) -> String {
        let names = [project.projectName] + model.tasks
            .filter { project.projectId != nil && $0.projectId == project.projectId }
            .map(\.projectName)
        return names.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "项目名称暂不可用"
    }

    /// 最近一次接收的异常数（预检问题 + 接收错误）：标题计数，并在首次出现时展开自动接收记录。
    private var intakeIssueCount: Int {
        guard let intake = executorStatus?.automation?.lastIntake else { return 0 }
        let preflight = (intake.projects ?? []).reduce(0) { $0 + ($1.preflight?.count ?? 0) }
        return preflight + (intake.errors?.count ?? 0)
    }

    private func refreshExecutorStatus() async {
        executorGeneration += 1
        let generation = executorGeneration
        let status = try? await model.client.run("executor-status", as: ExecutorStatusResponse.self)
        guard generation == executorGeneration else { return }
        if let status { applyExecutorStatus(status) }
    }

    private func applyExecutorStatus(_ status: ExecutorStatusResponse?) {
        let hadIntakeIssues = intakeIssueCount > 0
        executorStatus = status
        if !hadIntakeIssues && intakeIssueCount > 0 { intakeDetailOpen = true }
        if let limit = status?.automation?.maxActiveTasks {
            savedMaxActiveTasks = limit
            if !backgroundSeeded {
                maxActiveTasks = limit
                backgroundSeeded = true
            }
        }
    }

    /// 在途上限防抖提交：每次步进都作废上一次的等待；回到已保存值则不提交。
    private func scheduleMaxActiveCommit(_ value: Int) {
        maxActiveCommitTask?.cancel()
        maxActiveGeneration += 1
        guard backgroundSeeded, value != savedMaxActiveTasks else { return }
        let generation = maxActiveGeneration
        maxActiveCommitTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, generation == maxActiveGeneration else { return }
            await commitMaxActiveTasks(value, generation: generation)
        }
    }

    /// 提交在途上限；失败（或没有写入）时步进器退回读到的服务端值，失败原文显示在步进器下。
    private func commitMaxActiveTasks(_ value: Int, generation: Int) async {
        guard value != savedMaxActiveTasks else { return }
        maxActiveError = nil
        await model.setAutomationGlobal(maxActiveTasks: value, onError: { message in
            maxActiveError = message
        })
        await refreshExecutorStatus()
        if generation == maxActiveGeneration, maxActiveTasks != savedMaxActiveTasks {
            maxActiveTasks = savedMaxActiveTasks
        }
    }

    /// kp-rt01：评审单轮上限的说明随「是否已写独立值」变化，避免误导为已生效值。
    private var reviewTimeoutDetail: String {
        if savedReviewTimeoutMinutes == nil {
            return "未设置，跟随执行端上限（缺省 30 分钟）；调整为 5–240 分钟后即时保存。"
        }
        return "评审阶段单轮最长运行时间（5–240 分钟）；超时按失败转人工，重试会从零重跑。"
    }

    /// kp-rt01：把服务端秒数换算成步进器分钟（5–240）；nil = 跟随执行端上限。
    private func seedReviewTimeout(_ seconds: Int?) {
        let minutes = seconds.map { min(240, max(5, Int((Double($0) / 60.0).rounded()))) }
        let previous = savedReviewTimeoutMinutes
        savedReviewTimeoutMinutes = minutes
        if !reviewTimeoutSeeded {
            reviewTimeoutMinutes = minutes ?? 30
            reviewTimeoutSeeded = true
        } else if minutes != previous, reviewTimeoutMinutes == (previous ?? 30) {
            // 外部（CLI 或另一窗口）改了值且用户没动手：草稿跟随服务端重新落位。
            reviewTimeoutMinutes = minutes ?? 30
        }
    }

    /// 评审单轮上限防抖提交；草稿等于当前生效值（含「跟随执行端 = 30 分钟」）则不提交。
    private func scheduleReviewTimeoutCommit(_ minutes: Int) {
        reviewTimeoutCommitTask?.cancel()
        reviewTimeoutGeneration += 1
        guard reviewTimeoutSeeded, minutes != (savedReviewTimeoutMinutes ?? 30) else { return }
        let generation = reviewTimeoutGeneration
        reviewTimeoutCommitTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, generation == reviewTimeoutGeneration else { return }
            await commitReviewTimeout(minutes, generation: generation)
        }
    }

    /// 提交评审单轮上限；失败保留原文并退回已保存值（跟随执行端时退回 30 分钟）。
    private func commitReviewTimeout(_ minutes: Int, generation: Int) async {
        guard minutes != (savedReviewTimeoutMinutes ?? 30) else { return }
        reviewTimeoutError = nil
        do {
            try await model.setReviewTimeoutSeconds(minutes * 60)
        } catch {
            reviewTimeoutError = error.coreMessage
            if generation == reviewTimeoutGeneration {
                reviewTimeoutMinutes = savedReviewTimeoutMinutes ?? 30
            }
            return
        }
        if generation == reviewTimeoutGeneration {
            savedReviewTimeoutMinutes = minutes
        }
    }

    private var qoderModelHint: some View {
        Text("点击模型列表搜索并选择，也可手动输入；inherit 继承 Qoder 默认思考等级。目录读取不调用模型，具体模型支持的等级以 CLI 为准。")
            .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func qoderReadinessText(_ status: PlusBackendStatus?) -> String {
        let state = status?.available.map { $0 ? "CLI 接口可用" : "CLI 未安装或接口不可用" } ?? "CLI 就绪态未上报"
        let detail = status?.detail ?? status?.reason
        return state + (detail.map { "：\($0)" } ?? "") + "；认证与模型尚未实测"
    }

    private func cliModelEditor(_ title: String, model: Binding<String>, effort: Binding<String>,
                                efforts: [String], models: [PlannerModelEntry]? = nil,
                                managedByMagpie: Bool = false) -> some View {
        let choices = models?.filter { !($0.id ?? "").isEmpty }
        return LabeledContent {
            HStack(spacing: Spacing.s) {
                if !managedByMagpie {
                    TextField("模型", text: model)
                        .labelsHidden()
                        .font(.kpBody).textFieldStyle(.roundedBorder)
                        .frame(minWidth: 150, maxWidth: 220)
                        .accessibilityLabel("\(title)模型")
                }
                if !managedByMagpie, let choices {
                    Menu("模型列表") {
                        ForEach(choices) { item in
                            if let id = item.id {
                                Button(item.name ?? id) {
                                    model.wrappedValue = id
                                    let supported = plannerEffortOptions(for: id)
                                    if let first = supported.first, !supported.contains(effort.wrappedValue) {
                                        effort.wrappedValue = first
                                    }
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(choices.isEmpty)
                    .help("从本机 Codex 模型目录选择，也可手动输入模型标识")
                    .accessibilityLabel("\(title)模型列表")
                }
                if efforts.isEmpty {
                    TextField("思考等级", text: effort)
                        .labelsHidden()
                        .font(.kpBody).textFieldStyle(.roundedBorder)
                        .frame(width: 96)
                        .accessibilityLabel("\(title)思考等级")
                } else {
                    Picker("思考等级", selection: effort) {
                        if !efforts.contains(effort.wrappedValue) { Text(effort.wrappedValue).tag(effort.wrappedValue) }
                        ForEach(efforts, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .font(.kpBody)
                    .accessibilityLabel("\(title)思考等级")
                }
            }
        } label: {
            SettingsRowLabel(title: title,
                             detail: choices?.isEmpty == true ? "暂无模型目录，可手动输入"
                                : (efforts.isEmpty ? "能力未验证；按原样提交，由核心校验。" : nil))
        }
    }

    // MARK: 诊断与数据（KP-UI03）：复制诊断信息、打开数据目录

    // MARK: 工作树（KP-WT01）

    private var worktreeSection: some View {
        SettingsPanel(AdvancedGroup.worktrees.rawValue, systemImage: "folder") {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("工作树位置").font(.kpBody.weight(.semibold))
                    Text(verbatim: worktreeRoot.isEmpty ? (model.worktreeConfigError == nil ? "读取中…" : "未读取") : worktreeRoot)
                        .font(.kpLabel.monospaced()).foregroundStyle(Color.kpSecondary)
                        .textSelection(.enabled)
                    Text("各阶段使用独立工作树，更改位置需要先停止本机引擎。").font(.kpLabel).foregroundStyle(Color.kpSecondary)
                }
                Spacer(minLength: Spacing.s)
                Button("更改…") { beginWorktreeRelocate() }
                    .disabled(worktreeRoot.isEmpty)
            }
            ListRule()
            LabeledContent {
                Stepper(value: $worktreeRetentionDays, in: 1...90) {
                    Text("\(worktreeRetentionDays) 天").font(.kpBody).monospacedDigit()
                }
                .accessibilityLabel("完成后保留天数")
                .accessibilityValue("\(worktreeRetentionDays)")
                .disabled(!worktreeSeeded)
                .onChange(of: worktreeRetentionDays) { _, value in scheduleWorktreeRetention(value) }
            } label: {
                SettingsRowLabel(title: "完成后保留天数",
                                 detail: "任务结束满 N 天后归档并删除 plan、review 阶段树，保留 meta.json 与计划副本。")
            }
            if let error = worktreeRetentionError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent {
                Stepper(value: $worktreeConcurrency, in: 1...32) {
                    Text("\(worktreeConcurrency)").font(.kpBody).monospacedDigit()
                }
                .accessibilityLabel("规划与评审并发上限")
                .accessibilityValue("\(worktreeConcurrency)")
                .disabled(!worktreeSeeded)
                .onChange(of: worktreeConcurrency) { _, value in scheduleWorktreeConcurrency(value) }
            } label: {
                SettingsRowLabel(title: "规划/评审并发上限",
                                 detail: "同时占用阶段树的规划与评审上限（1–32）；超出时排队等待，不失败。")
            }
            if let error = worktreeConcurrencyError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let config = model.worktreeConfig {
                Text((model.worktreeConfigError == nil ? "" : "上次读取 · ") + worktreeSummary(config))
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.worktreeConfigError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试读取工作树配置") {
                    Task { await model.loadWorktreeConfig(measure: true) }
                }
                .font(.kpLabel)
            }
        }
        .task {
            await model.loadWorktreeConfig(measure: true)
        }
        .onChange(of: model.worktreeConfig, initial: true) { _, config in
            seedWorktree(from: config)
        }
        .sheet(isPresented: $showWorktreeRelocate) {
            WorktreeRelocateSheet(source: worktreeRoot,
                                  preview: { try await model.previewWorktreeRelocate(destination: $0, backupDir: worktreeBackupDir, operationId: $1) },
                                  confirm: { destination, operation, audit in
                                      _ = try await model.confirmWorktreeRelocate(destination: destination, backupDir: worktreeBackupDir,
                                                                                 operationId: operation, expectedAuditSha256: audit)
                                  }, onClose: { showWorktreeRelocate = false })
        }
    }

    private func worktreeSummary(_ config: WorktreeConfigDTO) -> String {
        var parts = ["\(config.tasks.count) 个任务"]
        if let size = config.allocatedDescription { parts.append("占用 \(size)") }
        parts.append("隔离 \(config.isolatedCount) 项")
        return parts.joined(separator: " · ")
    }

    private func seedWorktree(from config: WorktreeConfigDTO?) {
        guard let config else { return }
        worktreeRoot = config.worktreesRoot
        savedWorktreeRetentionDays = config.retentionDays
        savedWorktreeConcurrency = config.concurrencyLimit
        if !worktreeSeeded {
            worktreeRetentionDays = config.retentionDays
            worktreeConcurrency = config.concurrencyLimit
            worktreeSeeded = true
        }
    }

    private func scheduleWorktreeRetention(_ value: Int) {
        worktreeRetentionCommitTask?.cancel()
        worktreeRetentionGeneration += 1
        guard worktreeSeeded, value != savedWorktreeRetentionDays else { return }
        let generation = worktreeRetentionGeneration
        worktreeRetentionCommitTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, generation == worktreeRetentionGeneration else { return }
            worktreeRetentionError = nil
            do {
                try await model.setWorktreeRetentionDays(value)
            } catch {
                worktreeRetentionError = error.coreMessage
                worktreeRetentionDays = savedWorktreeRetentionDays
            }
        }
    }

    private func scheduleWorktreeConcurrency(_ value: Int) {
        worktreeConcurrencyCommitTask?.cancel()
        worktreeConcurrencyGeneration += 1
        guard worktreeSeeded, value != savedWorktreeConcurrency else { return }
        let generation = worktreeConcurrencyGeneration
        worktreeConcurrencyCommitTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, generation == worktreeConcurrencyGeneration else { return }
            worktreeConcurrencyError = nil
            do {
                try await model.setWorktreeConcurrencyLimit(value)
            } catch {
                worktreeConcurrencyError = error.coreMessage
                worktreeConcurrency = savedWorktreeConcurrency
            }
        }
    }

    private func beginWorktreeRelocate() {
        worktreeBackupDir = defaultWorktreeBackupDir()
        showWorktreeRelocate = true
    }

    private func defaultWorktreeBackupDir() -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return support
            .appendingPathComponent("KaneoPilot", isDirectory: true)
            .appendingPathComponent("backups", isDirectory: true)
            .appendingPathComponent("worktree-relocate-" + formatter.string(from: Date()), isDirectory: true)
            .path
    }

    private var diagnosticsDataSection: some View {
        SettingsPanel(AdvancedGroup.diagnostics.rawValue, systemImage: "stethoscope") {
            SettingsRow("复制诊断信息", detail: "引擎状态、检查结果、路径、调度参数与迁移记录；不含凭据。") {
                Button("复制") { Task { await copyDiagnostics() } }
                    .accessibilityLabel("复制诊断信息")
            }
            SettingsRow("打开数据目录", detail: dataDirectoryDetail) {
                Button("打开") { Workspace.openDirectory(of: dataDirectoryPath) }
                    .disabled(dataDirectoryPath == nil)
                    .accessibilityLabel("打开数据目录")
            }
            Text("完整诊断与在线诊断在「总览 · 环境」；暂停或恢复自动推进用侧栏底部或菜单栏。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ListRule()
            AutoArchiveSettingsRows()
        }
    }

    /// 数据目录：诊断里的状态目录；没有则取 DB 路径所在目录；都没有则为 nil（「打开」置灰）。
    private var dataDirectoryPath: String? {
        if let state = doctorDetail("state_root"), !state.isEmpty { return state }
        if let db = doctorDetail("db_writable"), !db.isEmpty {
            return (db as NSString).deletingLastPathComponent
        }
        return nil
    }

    private var dataDirectoryDetail: String {
        guard let path = dataDirectoryPath else { return "尚未取得数据目录（总览「环境」运行诊断后可用）" }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    /// 复制诊断信息：从未诊断时先静默跑一次离线诊断，再把纯文本放进剪贴板。
    private func copyDiagnostics() async {
        if model.doctor == nil { await model.runDoctor(quiet: true) }
        Workspace.copy(diagnosticsText)
        model.showToast("已复制诊断信息")
    }

    private func diagnosticLine(_ label: String, _ value: String?) -> String {
        let text = (value?.isEmpty == false) ? (value ?? "—") : "—"
        return "  \(label)：\(text)"
    }

    /// 诊断信息纯文本：引擎状态、诊断检查结果、路径、调度参数与队列、迁移记录。
    /// 只含核心已脱敏的诊断字段，不含凭据、令牌或配置里的密钥。
    private var diagnosticsText: String {
        var lines: [String] = ["KaneoPilot 诊断信息"]
        let headline = model.executorScheduler?.automationHeadline
        lines.append("引擎：\(headline?.text ?? "尚未读取引擎状态")；\(intakeSummaryText)")
        if backgroundSeeded { lines.append("全局在途上限：\(savedMaxActiveTasks)") }
        let checks = model.doctor?.checks ?? []
        if checks.isEmpty {
            lines.append("诊断检查：尚未运行诊断")
        } else {
            let skipped = checks.filter { $0.skipped == true }.count
            let failing = checks.filter { $0.skipped != true && $0.ok == false }.count
            lines.append("诊断检查（通过 \(checks.count - skipped - failing) 项 · 未通过 \(failing) 项 · 已跳过 \(skipped) 项）：")
            for check in checks {
                lines.append("  [\(accessibility(for: check))] \(Labels.doctorCheck(check.name))：\(check.detail ?? "—")")
            }
        }
        lines.append("路径：")
        lines.append(diagnosticLine("核心路径", model.client.location?.path ?? (model.coreFound ? nil : "未找到")))
        lines.append(diagnosticLine("DB 路径", doctorDetail("db_writable")))
        lines.append(diagnosticLine("Plan 根", doctorDetail("plan_root")))
        lines.append(diagnosticLine("仓库根", doctorDetail("repos_root")))
        lines.append(diagnosticLine("状态目录", doctorDetail("state_root")))
        let settings = model.overview?.settings
        lines.append("调度参数：")
        lines.append(diagnosticLine("领取间隔（租约）", settings?.leaseSeconds.map { "\($0) 秒" }))
        lines.append(diagnosticLine("监控间隔", settings?.monitorIntervalSeconds.map { "\($0) 秒" }))
        lines.append(diagnosticLine("计划扫描周期", settings?.planScanIntervalHours.map { "\($0) 小时" }))
        lines.append(diagnosticLine("计划扫描锚点", settings?.planScanAnchor))
        lines.append(diagnosticLine("上次计划扫描", TimeFormat.fullString(settings?.lastPlanScanAt)))
        lines.append(diagnosticLine("上次 tick", TimeFormat.fullString(model.overview?.lastTickAt)))
        lines.append(diagnosticLine("schema 版本", model.overview?.schemaVersion.map { "\($0)" }))
        if let tasks = model.overview?.counts?.tasks, !tasks.isEmpty {
            let text = tasks.keys.sorted().map { "\(Labels.stage($0)) \(tasks[$0] ?? 0)" }.joined(separator: "，")
            lines.append(diagnosticLine("任务", text))
        }
        if let requests = model.overview?.counts?.requests, !requests.isEmpty {
            let text = requests.keys.sorted().map { "\(Labels.requestStatus($0)) \(requests[$0] ?? 0)" }.joined(separator: "，")
            lines.append(diagnosticLine("请求", text))
        }
        if let migration = settings?.migration {
            lines.append("迁移记录：")
            lines.append(diagnosticLine("导入时间", TimeFormat.fullString(migration.at)))
            lines.append(diagnosticLine("备份路径", migration.backupPath))
        }
        return lines.joined(separator: "\n")
    }

    /// 契约缺口：路径只经 doctor 各项的 detail 字符串获得。
    private func doctorDetail(_ name: String) -> String? {
        model.doctor?.checks?.first(where: { $0.name == name })?.detail
    }
}

/// 连接和高级页共用运行端首页的分组底色与标题层级。
struct SettingsPanel<Content: View>: View {
    let title: String
    let systemImage: String
    let fillHeight: Bool
    let content: Content

    init(_ title: String, systemImage: String, fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.fillHeight = fillHeight
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label {
                Text(title).font(.kpSection)
            } icon: {
                Image(systemName: systemImage).foregroundStyle(Color.kpBlue)
            }
            .accessibilityAddTraits(.isHeader)
            GroupPanel(background: Color.kpWindow.opacity(0.5), border: Color.kpSeparator.opacity(0.6)) {
                VStack(alignment: .leading, spacing: Spacing.m) { content }
                    .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
                    .padding(Spacing.l)
            }
            .labeledContentStyle(SettingsPanelRowStyle())
            .toggleStyle(.switch)
        }
    }
}

private struct SettingsPanelRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Spacing.m) {
            configuration.label.frame(maxWidth: .infinity, alignment: .leading)
            configuration.content
        }
    }
}

/// 设置页只读行（Form 内）：左标签、右值（13pt，可选中），缺失值显示「—」（plan §S10 共用规则 3）。
private struct SettingsFieldRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value?.isEmpty == false ? value! : "—"
    }

    var body: some View {
        LabeledContent {
            Text(value)
                .font(.kpBody)
                .textSelection(.enabled)
        } label: {
            Text(label)
                .font(.kpBody)
        }
    }
}

/// 全局归档偏好经固定核心命令保存；关闭时也可先设置保留天数。
private struct AutoArchiveSettingsRows: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var config: AutoArchiveConfig?
    @State private var daysText = "7"
    @State private var loading = false
    @State private var saving = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var pendingSave: Task<Void, Never>?

    private var days: Int? {
        guard let value = Int(daysText), (1...3650).contains(value) else { return nil }
        return value
    }

    private var controlsDisabled: Bool { loading || saving || config == nil || model.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Toggle(isOn: Binding(
                get: { config?.enabled ?? false },
                set: { enabled in
                    pendingSave?.cancel()
                    guard let current = config else { return }
                    let retention = days ?? current.afterDays
                    Task { await save(enabled: enabled, afterDays: retention) }
                }
            )) {
                SettingsRowLabel(title: "已完成任务自动归档",
                                 detail: "全局生效；到期后移入归档，保留记录，可随时恢复。")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(controlsDisabled || (config?.enabled != true && days == nil))

            SettingsRow("完成后保留天数", detail: "1–3650 天；停止输入后保存，可先设置天数再开启。") {
                HStack(spacing: Spacing.s) {
                    TextField("天数", text: $daysText)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .accessibilityLabel("自动归档保留天数")
                        .onChange(of: daysText) { _, _ in scheduleSave() }
                        .onSubmit { commitDays() }
                    Text("天").font(.kpBody)
                }
                .disabled(controlsDisabled)
            }

            if loading || saving {
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text(saving ? "正在保存自动归档设置…" : "正在读取自动归档设置…")
                        .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                }
            }
            if config != nil && days == nil {
                SettingsNotice(text: "请输入 1 到 3650 的整数天数。",
                               icon: "exclamationmark.circle.fill", tone: Color.kpRed)
            }
            if let error = loadError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
                Button("重试读取自动归档设置") { Task { await load() } }
                    .disabled(loading || saving)
            }
            if let error = saveError {
                SettingsNotice(text: error, icon: "xmark.circle.fill", tone: Color.kpRed)
            }
            Text("启用本机引擎、调度台运行且未全局暂停时自动检查；已超过期限的任务将在下次检查归档。恢复后重新保留设定天数；历史任务没有完成时间时，从首次检查起计时。")
                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await load() }
        .onDisappear { pendingSave?.cancel() }
    }

    private func load() async {
        guard !loading && !saving else { return }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let response = try await model.client.run("get-auto-archive-config", payload: [:],
                                                      as: AutoArchiveConfigResponse.self)
            guard !Task.isCancelled else { return }
            config = response.config
            daysText = String(response.config.afterDays)
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.coreMessage
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        guard let current = config, let days, days != current.afterDays, !saving else { return }
        pendingSave = Task {
            do { try await Task.sleep(nanoseconds: 600_000_000) }
            catch { return }
            guard !Task.isCancelled else { return }
            await save(enabled: current.enabled, afterDays: days)
        }
    }

    private func commitDays() {
        pendingSave?.cancel()
        guard let current = config, let days else { return }
        Task { await save(enabled: current.enabled, afterDays: days) }
    }

    private func save(enabled: Bool, afterDays: Int) async {
        guard !saving && !loading, let current = config,
              current.enabled != enabled || current.afterDays != afterDays else { return }
        saving = true
        saveError = nil
        defer { saving = false }
        do {
            let response = try await model.client.run(
                "set-auto-archive-config", payload: ["enabled": enabled, "after_days": afterDays],
                as: AutoArchiveConfigResponse.self)
            config = response.config
            daysText = String(response.config.afterDays)
            model.showToast("已保存自动归档设置")
        } catch {
            saveError = error.coreMessage
        }
    }
}

/// 手动开发工作区（KP-DT03，protocol §5.35.2）：看板配置文件、最近扫描、按项目显示。
/// 只写核心里的偏好；不改配置文件，也不动各项目。
private struct ManualTrackSettingsRows: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var view: WorkspaceViewResponse?
    @State private var busy = false
    @State private var error: String?
    @State private var projectsExpanded = false
    /// 刚拨动的开关：重新扫描要一两秒，先按新值显示。
    @State private var pending: [String: Bool] = [:]

    private struct Row: Identifiable {
        let id: String
        let project: WorkspaceViewResponse.Project
    }

    /// 有设计包的排前，其余按名称。
    private var rows: [Row] {
        (view?.snapshot?.visibility ?? [:]).map { Row(id: $0.key, project: $0.value) }.sorted {
            if $0.project.hasDesign != $1.project.hasDesign { return $0.project.hasDesign }
            return $0.project.name.localizedStandardCompare($1.project.name) == .orderedAscending
        }
    }

    private func shown(_ row: Row) -> Bool { pending[row.id] ?? row.project.visible }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SettingsRow("看板配置文件",
                        detail: view?.config.linksFile ?? "选择看板的 links.json，「需要你」就会列出手动开发的事项。只读取，不改写。") {
                HStack(spacing: Spacing.s) {
                    if view?.configured == true {
                        Button("停用") { Task { await save(["links_file": NSNull()]) } }
                            .accessibilityLabel("停用手动开发")
                    }
                    Button("选择…") { chooseLinksFile() }
                        .accessibilityLabel("选择看板配置文件")
                }
                .disabled(busy || view == nil)
            }
            if view?.configured == true {
                SettingsRow("最近扫描", detail: scanDetail) {
                    Button("立即扫描") { Task { await scan() } }
                        .disabled(busy)
                }
                if !rows.isEmpty {
                    DisclosureGroup(isExpanded: $projectsExpanded) {
                        VStack(alignment: .leading, spacing: Spacing.m) {
                            ForEach(rows) { row in
                                Toggle(isOn: Binding(get: { shown(row) }, set: { on in Task { await setVisible(row, on) } })) {
                                    SettingsRowLabel(title: row.project.name,
                                                     detail: (row.project.path as NSString).abbreviatingWithTildeInPath
                                                         + (row.project.hasDesign ? "" : " · 没有设计包"))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .disabled(busy)
                            }
                        }
                        .padding(.top, Spacing.s)
                    } label: {
                        SettingsDisclosureLabel("显示的项目", summary: "\(rows.filter(shown).count) / \(rows.count)")
                    }
                }
            }
            if busy {
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描…").font(.kpLabel).foregroundStyle(Color.kpSecondary)
                }
            }
            if let message = error ?? view?.error ?? skillNotice {
                SettingsNotice(text: message, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await load() }
    }

    private var scanDetail: String {
        guard let ago = TimeFormat.ago(milliseconds: view?.scannedAt) else { return "还没扫描过。引擎运行时每 60 秒扫描一次。" }
        return "\(ago)。引擎运行时每 60 秒扫描一次。"
    }

    /// 技能读不了时设计包少「规范」一格，其余照常；没写技能目录不算错。
    private var skillNotice: String? {
        view?.snapshot?.skillError.flatMap { $0.hasPrefix("技能读不了") ? $0 : nil }
    }

    private func load() async {
        do { view = try await model.client.run("workspace-view", as: WorkspaceViewResponse.self) }
        catch { self.error = error.coreMessage }
    }

    private func scan() async {
        busy = true
        await model.scanManualTrack()
        error = model.manualScanError
        await load()
        pending = [:]
        busy = false
    }

    private func save(_ payload: [String: Any]) async {
        busy = true
        error = nil
        do {
            _ = try await model.client.run("set-workspace-config", payload: payload)
        } catch {
            self.error = error.coreMessage
            pending = [:]
            busy = false
            return
        }
        await scan()
    }

    /// 拨回默认值时删掉单独设置，以后默认口径变了会跟着变。
    private func setVisible(_ row: Row, _ on: Bool) async {
        pending[row.id] = on
        await save(["visible": [row.id: on == row.project.default ? NSNull() : on as Any]])
    }

    private func chooseLinksFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "选择"
        if let current = view?.config.linksFile {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await save(["links_file": url.path]) }
        }
    }
}

/// 设置页提示行：正文用 primary，令牌色只落在图标上（plan §S10 共用规则 1、7）。
struct SettingsNotice: View {
    let text: String
    let icon: String
    let tone: Color

    var body: some View {
        Label {
            Text(text)
                .font(.kpLabel)
                .foregroundStyle(Color.primary)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(tone)
        }
    }
}

/// 设置行左侧（ui-spec §4.9 行结构，对齐设计画板）：标题 13pt，其下一行 12pt 次要色说明；
/// `status` 给出时标题前加 8pt 状态圆点（令牌色，文字仍用主色）。开关、选择器的标签也用它。
struct SettingsRowLabel: View {
    let title: String
    var detail: String? = nil
    var status: Color? = nil
    var selectable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Spacing.s) {
                if let status {
                    Circle().fill(status).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                Text(title).font(.kpBody)
            }
            if let detail, !detail.isEmpty {
                if selectable {
                    Text(detail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    Text(detail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// 折叠行标签（ui-spec §4.9 行结构）：左 13pt 标题，右 12pt 次要色摘要。
struct SettingsDisclosureLabel: View {
    let title: String
    let summary: String?

    init(_ title: String, summary: String? = nil) {
        self.title = title
        self.summary = summary
    }

    var body: some View {
        HStack(spacing: Spacing.m) {
            Text(title).font(.kpBody)
            Spacer(minLength: 0)
            if let summary, !summary.isEmpty {
                Text(summary)
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// 设置行：左侧 `SettingsRowLabel`，右侧同一行放控件（按钮、选择器、值）。
struct SettingsRow<Trailing: View>: View {
    let title: String
    let detail: String?
    let status: Color?
    let trailing: Trailing

    init(_ title: String, detail: String? = nil, status: Color? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.status = status
        self.trailing = trailing()
    }

    var body: some View {
        LabeledContent {
            trailing
        } label: {
            SettingsRowLabel(title: title, detail: detail, status: status, selectable: true)
        }
    }
}

extension SettingsRow where Trailing == EmptyView {
    init(_ title: String, detail: String? = nil, status: Color? = nil) {
        self.init(title, detail: detail, status: status) { EmptyView() }
    }
}

// MARK: - KP-UI03 共用组件：编辑面板、角色摘要行、未保存更改栏

/// 设置编辑面板（ui-spec §4.9「编辑面板」）：页眉是标题加一句范围；正文是可滚动的分组表单，
/// 加载中整体禁用（避免重读的响应覆盖正在输入的草稿）；脚栏固定一行——左侧是无法保存的原因
/// （有则，原因优先）或保存状态句，右侧「取消」「保存」。Esc 等于取消，Return 等于保存（可用时）；
/// 保存期间两个按钮都不可用，防止重复提交。保存失败的核心原文显示在脚栏上方，可选中。
struct SettingsEditSheet<Content: View>: View {
    let title: String
    let icon: String
    let scope: String
    let cancelAccessibilityLabel: String
    let saveAccessibilityLabel: String
    let idealHeight: CGFloat
    let canSave: Bool
    let blockReason: String?
    let statusText: String?
    let saveError: String?
    let saving: Bool
    let loading: Bool
    let onCancel: () -> Void
    let onSave: () -> Void
    private let content: Content

    init(title: String,
         icon: String,
         scope: String,
         cancelAccessibilityLabel: String,
         saveAccessibilityLabel: String,
         idealHeight: CGFloat = 520,
         canSave: Bool,
         blockReason: String? = nil,
         statusText: String? = nil,
         saveError: String? = nil,
         saving: Bool = false,
         loading: Bool = false,
         onCancel: @escaping () -> Void,
         onSave: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.scope = scope
        self.cancelAccessibilityLabel = cancelAccessibilityLabel
        self.saveAccessibilityLabel = saveAccessibilityLabel
        self.idealHeight = idealHeight
        self.canSave = canSave
        self.blockReason = blockReason
        self.statusText = statusText
        self.saveError = saveError
        self.saving = saving
        self.loading = loading
        self.onCancel = onCancel
        self.onSave = onSave
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSheetHeader(title: title, icon: icon, scope: scope)
            Form { content }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .background(Color.kpControl)
                .disabled(loading)
            Divider()
            footer
        }
        .frame(minWidth: 600, idealWidth: 640, maxWidth: .infinity,
               minHeight: 360, idealHeight: idealHeight, maxHeight: .infinity)
        .background(Color.kpControl)
        .interactiveDismissDisabled(saving)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let saveError, !saveError.isEmpty {
                SettingsNotice(text: saveError, icon: "xmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Spacing.s) {
                if let blockReason, !blockReason.isEmpty {
                    SettingsNotice(text: "保存不可用：\(blockReason)",
                                   icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let statusText, !statusText.isEmpty {
                    Text(statusText)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Spacing.m)
                if saving || loading {
                    ProgressView().controlSize(.small)
                }
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                    .accessibilityLabel(cancelAccessibilityLabel)
                Button(saving ? "保存中…" : "保存", action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave || saving || loading)
                    .accessibilityLabel(saveAccessibilityLabel)
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.m)
    }
}

struct WorktreeRelocateSheet: View {
    let source: String
    let preview: (String, String) async throws -> WorktreeRelocatePreviewDTO
    let confirm: (String, String, String) async throws -> Void
    let onClose: () -> Void

    private struct CheckedLocation {
        let source: String
        let destination: String
        let operation: String
        let result: WorktreeRelocatePreviewDTO
    }

    @State private var destination = ""
    @State private var pending: String?
    @State private var checked: CheckedLocation?
    @State private var committing = false
    @State private var error: String?
    @State private var showMoves = false

    private var ready: CheckedLocation? {
        guard let checked, checked.destination == destination, checked.source == source,
              checked.result.isReady, checked.result.dryRun != false,
              checked.result.auditSha256?.isEmpty == false else { return nil }
        return checked
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSheetHeader(title: "更改工作树位置", icon: "folder",
                                scope: "迁移整个工作树根目录。预览和迁移前请先停止本机引擎。")
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text("当前位置").font(.kpLabel).foregroundStyle(.secondary)
                        Text(verbatim: source).font(.kpLabel.monospaced()).textSelection(.enabled)
                    }
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Text("新位置").font(.kpSection)
                        HStack {
                            TextField("填写尚未创建的目录绝对路径", text: Binding(get: { destination }, set: setDestination))
                                .textFieldStyle(.roundedBorder).accessibilityLabel("新位置")
                            Button("选择…") { pickDestination() }
                        }.disabled(committing)
                    }
                    if let error {
                        SettingsNotice(text: error, icon: "exclamationmark.circle.fill", tone: .kpOrange)
                    }
                    if let checked { previewContent(checked.result) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(Spacing.l)
            }
            Divider()
            HStack {
                Button("取消") { pending = nil; onClose() }.keyboardShortcut(.cancelAction).disabled(committing)
                Spacer()
                if pending != nil || committing { ProgressView().controlSize(.small) }
                Button("预览") { readPreview() }
                    .disabled(!destination.hasPrefix("/") || pending != nil || committing)
                Button(committing ? "正在迁移…" : "确认迁移") { move() }
                    .buttonStyle(.borderedProminent).disabled(ready == nil || committing || pending != nil)
            }.padding(.horizontal, Spacing.l).padding(.vertical, Spacing.m)
        }.frame(width: 580, height: 440)
            .interactiveDismissDisabled(committing)
            .onChange(of: source) { if !committing { invalidate() } }
            .onDisappear { pending = nil }
    }

    @ViewBuilder private func previewContent(_ result: WorktreeRelocatePreviewDTO) -> some View {
        GroupPanel {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Label(ready != nil ? "可以迁移" : "暂不可迁移", systemImage: ready != nil ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.kpSection).foregroundStyle(ready != nil ? Color.kpGreen : Color.kpOrange)
                if result.isReady && ready == nil {
                    Text("未取得有效预览凭据，请重新预览。").font(.kpLabel)
                }
                ForEach(result.blockers ?? []) { blocker in
                    Text(blocker.detail ?? blocker.code).font(.kpLabel).textSelection(.enabled)
                }
                let counts = [result.worktreeCount.map { "\($0) 个工作树" }, result.repositoryCount.map { "\($0) 个仓库" },
                              result.poolSlotCount.map { "\($0) 个槽位" }, result.currentLeaseCount.map { "\($0) 份租约" }].compactMap { $0 }
                if !counts.isEmpty { Text(counts.joined(separator: " · ")).font(.kpBody) }
                if let backup = result.backupDir {
                    Text("备份位置").font(.kpLabel).foregroundStyle(.secondary)
                    Text(verbatim: backup).font(.kpLabel.monospaced()).textSelection(.enabled)
                }
            }.padding(Spacing.m)
        }
        if let moves = result.moves, !moves.isEmpty {
            DisclosureGroup("移动清单", isExpanded: $showMoves) {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    ForEach(moves) { item in
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(item.taskId).font(.kpBody.weight(.medium))
                            if let from = item.from { Text("从 \(from)") }
                            if let to = item.to { Text("到 \(to)") }
                        }.font(.kpLabel).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.disclosureGroupStyle(DetailDisclosureStyle(systemImage: "list.bullet", itemCount: moves.count))
        }
    }

    private func invalidate() {
        pending = nil
        checked = nil
        error = nil
        showMoves = false
    }

    private func setDestination(_ value: String) {
        guard !committing, destination != value else { return }
        destination = value
        invalidate()
    }

    private func pickDestination() {
        let panel = NSSavePanel()
        panel.title = "选择新的工作树根位置"
        panel.prompt = "选择"
        panel.nameFieldStringValue = "managed-worktrees"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { setDestination(url.path) }
    }

    private func readPreview() {
        invalidate()
        let operation = UUID().uuidString, path = destination, original = source
        pending = operation
        Task {
            defer { if pending == operation { pending = nil } }
            do {
                let result = try await preview(path, operation)
                guard pending == operation else { return }
                checked = CheckedLocation(source: original, destination: path, operation: operation, result: result)
            } catch {
                if pending == operation { self.error = error.coreMessage }
            }
        }
    }

    private func move() {
        guard !committing, pending == nil, let ready, let audit = ready.result.auditSha256 else { return }
        committing = true
        error = nil
        Task {
            defer { committing = false }
            do {
                try await confirm(ready.destination, ready.operation, audit)
                onClose()
            } catch {
                self.error = error.coreMessage
            }
        }
    }
}

/// 面板页眉：标题（15pt，heading）加一句范围说明。
struct SettingsSheetHeader: View {
    let title: String
    let icon: String
    let scope: String

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: icon).font(.kpTitle).foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: Radius.group))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title).font(.kpTitle).accessibilityAddTraits(.isHeader)
                Text(scope).font(.kpLabel).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.xl).padding(.vertical, Spacing.m)
        .background(Color.kpWindow)
        .overlay(alignment: .bottom) { ListRule() }
    }
}

/// 管理面板（Desktop 自动领取）：正文里的开关与按钮即时生效，脚栏只有「完成」；Esc 与 Return 都关闭。
struct SettingsManageSheet<Content: View>: View {
    let title: String
    let scope: String
    let idealHeight: CGFloat
    let onDone: () -> Void
    private let content: Content

    init(title: String,
         scope: String,
         idealHeight: CGFloat = 440,
         onDone: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.scope = scope
        self.idealHeight = idealHeight
        self.onDone = onDone
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSheetHeader(title: title, icon: "calendar.badge.clock", scope: scope)
            Form { content }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .background(Color.kpControl)
            Divider()
            HStack(spacing: Spacing.s) {
                Spacer(minLength: 0)
                Button("完成", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.m)
        }
        .frame(minWidth: 600, idealWidth: 640, maxWidth: .infinity,
               minHeight: 360, idealHeight: idealHeight, maxHeight: .infinity)
        .background(Color.kpControl)
    }
}

private struct RoleConfigurationSummary {
    let backend: String
    let details: String
    var context: String? = nil
}

/// 首页仅展示已读取的配置；编辑与重试分别沿用各角色自己的入口。
private struct RoleSummaryCard: View {
    let compact: Bool
    let role: String
    let systemImage: String
    let summary: RoleConfigurationSummary?
    let readiness: String
    let tone: Color
    var loading = false
    var loadError: String? = nil
    var retryAccessibilityLabel = "重试读取"
    let onRetry: () -> Void
    let onEdit: () -> Void

    var body: some View {
        GroupPanel(background: Color.kpWindow.opacity(0.5), border: Color.kpSeparator.opacity(0.6)) {
            if compact {
                HStack(alignment: .center, spacing: Spacing.m) {
                    roleLabel
                    configuration.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: Spacing.xs) {
                        status
                        actions
                    }
                }
                .padding(Spacing.m)
            } else {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    roleLabel
                    configuration
                }
                .padding(Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                ListRule()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spacing.s) {
                        status.fixedSize()
                        Spacer(minLength: 0)
                        actions
                    }
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        status
                        actions
                    }
                }
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, Spacing.s)
            }
        }
    }

    private var roleLabel: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: systemImage).font(.kpBody.weight(.semibold)).foregroundStyle(Color.kpBlue)
                .frame(width: 28, height: 28)
                .background(Color.kpBlue.opacity(0.10), in: RoundedRectangle(cornerRadius: Radius.control))
                .accessibilityHidden(true)
            Text(role).font(.kpBody.weight(.semibold))
        }
        .fixedSize()
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let summary {
                if loadError != nil {
                    Text("上次读取").font(.kpLabel).foregroundStyle(Color.kpSecondary)
                }
                Text(summary.backend).font(compact ? .kpSection : .kpTitle)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(summary.details)
                    if let context = summary.context, !context.isEmpty {
                        Text(context)
                    }
                }
                .font(.kpLabel).foregroundStyle(Color.kpSecondary)
            } else if !loading && loadError == nil {
                Text("尚未读取配置").font(.kpLabel).foregroundStyle(Color.kpSecondary)
            }
            if let loadError, !loadError.isEmpty {
                Text(loadError).font(.kpLabel).foregroundStyle(Color.kpRed)
            }
        }
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private var status: some View {
        HStack(spacing: Spacing.xs) {
            if loading {
                ProgressView().controlSize(.small)
                Text("读取中")
            } else {
                Circle().fill(loadError == nil ? tone : Color.kpRed).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(loadError == nil ? readiness : "读取失败")
            }
        }
        .font(.kpLabel).foregroundStyle(Color.kpSecondary)
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: Spacing.s) {
            if loadError != nil {
                Button("重试", action: onRetry).disabled(loading).accessibilityLabel(retryAccessibilityLabel)
            }
            Button("编辑…", action: onEdit).accessibilityLabel("编辑\(role)配置")
        }
        .controlSize(.small).fixedSize()
    }
}

/// 项目页窗口底部的未保存更改栏（ui-spec §4.11）：「有 N 项未保存更改 · 行名」，右侧「放弃」「保存」。
/// 无改动时调用方不放这条栏；保存不可用时原因写在栏里；保存期间两个按钮都不可用。
struct UnsavedChangesBar: View {
    let count: Int
    let rowNames: [String]
    let canSave: Bool
    let blockReason: String?
    let saving: Bool
    let onDiscard: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: Spacing.m) {
                Circle().fill(Color.kpOrange).frame(width: 8, height: 8).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("有 \(count) 项未保存更改")
                        .font(.kpBody)
                    if !rowNames.isEmpty {
                        Text(rowNames.joined(separator: " · "))
                            .font(.kpLabel)
                            .foregroundStyle(Color.kpSecondary)
                    }
                    if let blockReason, !blockReason.isEmpty {
                        SettingsNotice(text: "保存不可用：\(blockReason)",
                                       icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if saving {
                    ProgressView().controlSize(.small)
                }
                Button("放弃", action: onDiscard)
                    .disabled(saving)
                    .accessibilityLabel("放弃未保存的更改")
                Button(saving ? "保存中…" : "保存", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave || saving)
                    .accessibilityLabel("保存项目更改")
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            .background(Color.kpControl)
        }
    }
}

private struct QoderModelEditor: View {
    let title: String
    @Binding var modelId: String
    @Binding var effort: String
    @EnvironmentObject private var model: AppViewModel
    @State private var catalog: QoderModelCatalog?
    @State private var loading = false
    @State private var errorText: String?
    @State private var search = ""
    @State private var showCatalog = false

    private var filteredModels: [QoderModelCandidate] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = catalog?.models ?? []
        guard !query.isEmpty else { return candidates }
        return candidates.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    private var consumptionDetail: String {
        guard let catalog else { return "消耗倍率：打开模型列表读取" }
        let detail = catalog.models.first(where: { $0.matches(modelId) })?.consumptionDetail
            ?? "消耗倍率：目录未提供，倍率未知"
        return errorText == nil ? detail : "上次读取 · \(detail)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(title).font(.kpBody)
            HStack(spacing: Spacing.s) {
                TextField("模型", text: $modelId)
                    .font(.kpBody)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(title)模型")
                Button {
                    search = ""
                    showCatalog = true
                } label: {
                    Label("模型列表", systemImage: "list.bullet")
                }
                .buttonStyle(.borderless)
                .help("读取 Qoder 模型列表并搜索；不调用模型")
                .accessibilityLabel("\(title)模型列表")
                .popover(isPresented: $showCatalog) {
                    catalogPopover
                        .task {
                            if catalog == nil { await loadCatalog() }
                        }
                }
            }
            Text(consumptionDetail)
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(title)消耗参考：\(consumptionDetail)")
            Picker("思考等级", selection: $effort) {
                if !CLIModelConfig.qoderEfforts.contains(effort) {
                    Text(effort).tag(effort)
                }
                ForEach(CLIModelConfig.qoderEfforts, id: \.self) { level in
                    Text(level).tag(level)
                }
            }
            .font(.kpBody)
            .accessibilityLabel("\(title)思考等级")
        }
    }

    private var catalogPopover: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            TextField("搜索模型", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("\(title)搜索模型")
            if loading {
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text("正在读取模型列表…").font(.kpSmall)
                }
            }
            if let errorText {
                SettingsNotice(text: errorText, icon: "exclamationmark.circle.fill", tone: Color.kpRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let catalog {
                if errorText != nil {
                    SettingsNotice(text: "更新失败，以下为上次读取结果", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                }
                if filteredModels.isEmpty {
                    Text(catalog.models.isEmpty ? "未读取到可用模型" : "没有匹配的模型")
                        .font(.kpBody)
                        .foregroundStyle(Color.kpSecondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(filteredModels) { candidate in
                                Button {
                                    modelId = candidate.id
                                    showCatalog = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                                            Text(candidate.name).font(.kpBody)
                                            Spacer(minLength: Spacing.s)
                                            Text(candidate.consumptionSummary)
                                                .font(.kpLabel)
                                                .foregroundStyle(Color.kpSecondary)
                                        }
                                        Text(candidate.id)
                                            .font(.kpLabel)
                                            .foregroundStyle(Color.kpSecondary)
                                            .lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("\(candidate.id)\n\(candidate.consumptionDetail)")
                                .padding(.vertical, 5)
                            }
                        }
                    }
                    .frame(height: 240)
                }
                Text("已读取 \(catalog.models.count) 个模型；认证与模型可用性尚未验证")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                Text(catalog.multiplierSource == "qoder_cli_live"
                     ? "来源：Qoder CLI 本次目录。倍率随优惠变化，实际扣费以 Qoder 为准。"
                     : "目录未提供倍率来源。")
                    .font(.kpLabel)
                    .foregroundStyle(Color.kpSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("重新读取") { Task { await loadCatalog() } }
                .disabled(loading)
                .accessibilityLabel("重新读取\(title)模型列表")
        }
        .frame(width: 360)
        .padding(Spacing.m)
    }

    @MainActor
    private func loadCatalog() async {
        guard !loading else { return }
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            catalog = try await model.client.run("qoder-model-catalog", timeout: 40,
                                                 as: QoderModelCatalog.self)
        } catch {
            errorText = error.coreMessage
        }
    }
}

// MARK: - v4 §4.10 角色 Plus 运行端编辑块（规划 / Review 共用）

/// 一个角色（规划 / Review）的 Plus 五字段编辑块：
/// 连接文件 + provider/model（只读目录候选 + 模型搜索弹层）+ thinking_level；
/// 规划与 Review 固定 auto（不提供选择）。
/// 候选来自只读 `pi-desktop-catalog`，只在**空草稿**里填 Plus 明确默认值，
/// 不重载已保存配置、不调用 set-*；响应必须属于本次连接路径/provider 修订。
private struct PlusRoleEditor: View {
    /// 角色名（"规划" / "Review"），用于可读名称。
    let roleName: String
    let fixedPermission: String
    /// 该角色已有已保存的桌面块 → 只加载候选并提示不可用，不改草稿。
    let hasSavedDesktopConfig: Bool
    @Binding var modelSource: String
    @Binding var connectionFile: String
    @Binding var providerId: String
    @Binding var modelId: String
    @Binding var thinkingLevel: String

    @EnvironmentObject private var model: AppViewModel

    @State private var catalog: PiDesktopCatalogResponse?
    @State private var loading = false
    @State private var errorText: String?
    @State private var notice: String?
    @State private var generation = 0
    @State private var revision = 0
    @State private var providerSearch = ""
    @State private var modelSearch = ""
    @State private var modelPopover = false
    @State private var settingDefaultPath = false
    @State private var advancedExpanded = false

    var body: some View {
        Group {
            LabeledContent("模型配置方式") {
                Picker("模型配置方式", selection: $modelSource) {
                    Text("跟随 Plus 当前模型").tag("inherit")
                    Text("临时指定模型").tag("custom")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("\(roleName) Plus 模型配置方式")
            }
            .font(.kpBody)
            // kp-mag06：两种模式的语义写清楚——跟随由 Magpie 决定，临时指定只
            // 影响本角色。
            Text(modelSource == "inherit"
                 ? "跟随 Plus 当前默认服务商与模型：Magpie 接管时就是 Magpie Agents 页选中的模型，换模型不必改这里。"
                 : "临时指定模型只对本角色生效：从 Plus 本地目录挑一个模型，不改变 Magpie 的全局选择。")
                .font(.kpLabel)
                .foregroundStyle(Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup(isExpanded: $advancedExpanded) {
                TextField("连接文件路径（默认 ~/.pi-desktop-plus/mcp-control.json）",
                          text: $connectionFile)
                    .font(.kpBody)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(roleName) Plus 连接文件路径")
                    .onChange(of: connectionFile) { _, _ in
                        if settingDefaultPath {
                            settingDefaultPath = false
                        } else {
                            invalidate()
                        }
                    }
            } label: {
                SettingsDisclosureLabel("连接文件路径（随\(roleName)配置保存）",
                                        summary: connectionFile.isEmpty ? "默认路径" : connectionFile)
            }

            if modelSource == "inherit" {
                if let resolved = catalog?.resolvedDefault {
                    SettingsFieldRow("Plus 默认模型", "\(resolved.providerId) / \(resolved.modelId) · \(resolved.thinkingLevel)")
                } else if let detail = catalog?.defaultDetail {
                    SettingsNotice(text: "默认模型解析提示：\(detail)", icon: "exclamationmark.triangle.fill", tone: Color.kpOrange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    SettingsFieldRow("Plus 默认模型", "未解析（切换时自动动态解析）")
                }
            } else {
                LabeledContent("服务商") {
                    HStack(spacing: Spacing.s) {
                        TextField("服务商", text: $providerId)
                            .labelsHidden()
                            .font(.kpBody)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("\(roleName) Plus 服务商").help("provider_id")
                            .onChange(of: providerId) { _, _ in
                                invalidate()
                                Task { await refresh() }
                            }
                        if !providers.isEmpty {
                            Menu {
                                ForEach(filteredProviders) { provider in
                                    Button(providerLabel(provider)) {
                                        providerId = provider.id
                                    }
                                }
                            } label: {
                                Image(systemName: "list.bullet")
                            }
                            .menuIndicator(.hidden)
                            .help("选择 Plus provider 候选")
                            .accessibilityLabel("\(roleName) Plus 服务商候选")
                        }
                    }
                }
                .font(.kpBody)
                LabeledContent("模型") {
                    HStack(spacing: Spacing.s) {
                        if !models.isEmpty {
                            Button {
                                modelSearch = ""
                                modelPopover = true
                            } label: {
                                Image(systemName: "list.bullet")
                            }
                            .buttonStyle(.borderless)
                            .help("选择 Plus 模型候选（可搜索）")
                            .accessibilityLabel("\(roleName) Plus 模型候选")
                            .popover(isPresented: $modelPopover) {
                                VStack(alignment: .leading, spacing: Spacing.s) {
                                    TextField("搜索模型", text: $modelSearch)
                                        .textFieldStyle(.roundedBorder)
                                        .accessibilityLabel("搜索 Plus 模型")
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 0) {
                                            ForEach(filteredModels) { candidate in
                                                Button {
                                                    modelId = candidate.id
                                                    modelPopover = false
                                                } label: {
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text(candidate.name ?? candidate.id)
                                                        Text(candidate.id)
                                                            .font(.kpLabel)
                                                            .foregroundStyle(Color.kpSecondary)
                                                    }
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                .buttonStyle(.plain)
                                                .padding(.vertical, 5)
                                            }
                                        }
                                    }
                                    .frame(width: 320, height: 240)
                                }
                                .padding(Spacing.m)
                            }
                        }
                        TextField("模型", text: $modelId)
                            .labelsHidden()
                            .font(.kpBody)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("\(roleName) Plus 模型").help("model_id")
                            .onChange(of: modelId) { _, _ in invalidate(clear: false) }
                    }
                }
                .font(.kpBody)
                Picker("思考等级", selection: $thinkingLevel) {
                    if !thinkingLevel.isEmpty
                        && !thinkingOptions.contains(thinkingLevel) {
                        Text("\(thinkingLevel)（当前值）").tag(thinkingLevel)
                    }
                    ForEach(thinkingOptions, id: \.self) { level in
                        Text(level).tag(level)
                    }
                }
                .accessibilityLabel("\(roleName) Plus 思考等级").help("thinking_level")
                .onChange(of: thinkingLevel) { _, _ in invalidate(clear: false) }
                if let scopeText = thinkingScopeText {
                    Text(scopeText)
                        .font(.kpLabel)
                        .foregroundStyle(Color.kpSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // 两个角色使用各自固定权限，不由模型目录覆盖。
            SettingsFieldRow("权限模式",
                     "\(fixedPermission)（固定）")
            SettingsRow(statusText, status: statusColor) {
                Button(loading ? "读取中…" : "重新获取 Plus 列表") {
                    Task { await refresh() }
                }
                .disabled(loading)
                .help("只读 pi-desktop-catalog：读取 provider/模型候选与 Plus 明确默认值；"
                      + "不写配置、不调用模型")
                .accessibilityLabel("重新获取 \(roleName) Plus 列表")
            }
        }
        .task(id: modelSource) { await refresh() }
    }

    // MARK: 候选

    private var providers: [PiDesktopCatalogProvider] {
        catalog?.providers.filter { $0.enabled != false } ?? []
    }

    private var filteredProviders: [PiDesktopCatalogProvider] {
        let query = providerSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return providers }
        return providers.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || ($0.name ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private var models: [PiDesktopCatalogModel] {
        catalog?.selectedModels ?? []
    }

    private var filteredModels: [PiDesktopCatalogModel] {
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || ($0.name ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private func providerLabel(_ provider: PiDesktopCatalogProvider) -> String {
        guard let name = provider.name, !name.isEmpty else { return provider.id }
        return "\(name)（\(provider.id)）"
    }

    /// 该模型的思考等级候选：目录给出明确子集时只用子集，缺失时列合法枚举。
    private var thinkingOptions: [String] {
        guard let current = models.first(where: { $0.id == trimmed(modelId) }),
              let levels = current.thinkingLevels, !levels.isEmpty else {
            return ExecPiDesktopConfig.thinkingLevels
        }
        return levels
    }

    private var thinkingScopeText: String? {
        guard let current = models.first(where: { $0.id == trimmed(modelId) }),
              (current.thinkingLevels ?? []).isEmpty else { return nil }
        return "支持范围未确认：Plus 目录未提供该模型的思考等级，已列出合法枚举。"
    }

    /// 目录状态圆点：失败红、需处理橙、已读取绿，其余灰。
    private var statusColor: Color {
        if errorText != nil { return Color.kpRed }
        if notice != nil { return Color.kpOrange }
        if let catalog { return catalog.selectedProvider == nil ? Color.kpOrange : Color.kpGreen }
        return Color.kpGray
    }

    private var statusText: String {
        if let errorText { return errorText }
        if let notice { return notice }
        if let catalog {
            if catalog.selectedProvider == nil {
                return "Plus 未取得可用 provider"
            }
            return "已读取 Plus 目录：\(models.count) 个模型"
                + (catalog.catalogSource.map { "（来源 \($0)）" } ?? "")
        }
        return loading ? "正在读取 Plus 目录…" : "Plus 目录未读取"
    }

    // MARK: 读取与空草稿播种

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func invalidate(clear: Bool = true) {
        generation += 1
        revision += 1
        loading = false
        if clear { catalog = nil }
    }

    private func refresh() async {
        if trimmed(connectionFile).isEmpty {
            settingDefaultPath = true
            connectionFile = ExecPiDesktopConfig.defaultConnectionFile
        }
        let connection = trimmed(connectionFile)
        guard !connection.isEmpty else { return }
        generation += 1
        let currentGeneration = generation
        let currentRevision = revision
        loading = true
        errorText = nil
        notice = nil
        defer {
            if currentGeneration == generation { loading = false }
        }
        do {
            var payload: [String: Any] = ["connection_file": connection]
            // kp-mag06：inherit 只跟随 Plus 当前默认，不再把草稿里可能残留的
            // 旧 provider_id 发给目录命令（否则会报「不存在或已禁用」）。
            if modelSource != "inherit" {
                let provider = trimmed(providerId)
                if !provider.isEmpty { payload["provider_id"] = provider }
            }
            let response = try await model.client.run(
                "pi-desktop-catalog", payload: payload,
                as: PiDesktopCatalogResponse.self)
            guard !Task.isCancelled, currentGeneration == generation,
                  currentRevision == revision else { return }
            catalog = response
            applyDefaults(response)
        } catch {
            guard !Task.isCancelled, currentGeneration == generation else { return }
            errorText = error.coreMessage
        }
    }
    /// 只在空草稿里填 Plus 明确默认值（§5.23.6 默认规则；共用纯函数
    /// PlusDraftSeeder，便于用固定夹具核对）。已有已保存桌面块时只提示
    /// 候选不可用，不改草稿。
    private func applyDefaults(_ response: PiDesktopCatalogResponse) {
        let outcome = PlusDraftSeeder.apply(
            catalog: response,
            draft: PlusDraftSeeder.Draft(
                connectionFile: connectionFile,
                providerId: providerId,
                modelId: modelId,
                thinkingLevel: thinkingLevel),
            hasSavedDesktopConfig: hasSavedDesktopConfig && modelSource == "custom")
        if outcome.draft.providerId != providerId {
            providerId = outcome.draft.providerId
        }
        if outcome.draft.modelId != modelId {
            modelId = outcome.draft.modelId
        }
        if outcome.draft.thinkingLevel != thinkingLevel {
            thinkingLevel = outcome.draft.thinkingLevel
        }
        notice = outcome.notice
    }
}


// MARK: - §5.33 Magpie 接管（2026-11-22）

/// 运行端白名单（用户 2026-11-22 口径）：
/// 规划 / 执行 / 评审共用同一套运行端：Codex CLI 与 Pi-Desktop-Plus。
/// Claude、Qoder 暂不启用，Codex Desktop 与 pi 不再支持——三个面板都不再列出，
/// 读到旧值时回落到默认并在面板里给同一条橙色提示。
enum RoleBackends {
    static let planner = ["codex", "pi_desktop"]
    static let plannerDefault = "codex"
    static let review = ["codex", "pi_desktop"]
    static let reviewDefault = "codex"
}
