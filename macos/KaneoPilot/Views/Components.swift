import SwiftUI
import AppKit

// MARK: - 冻结度量（ui-spec §3，第二轮刻度）

extension Font {
    static let kpSmall = Font.system(size: 11)
    static let kpLabel = Font.system(size: 12)
    static let kpBody = Font.system(size: 13)
    static let kpSection = Font.system(size: 15, weight: .semibold)
    static let kpTitle = Font.system(size: 18, weight: .semibold)
    static let kpMetric = Font.system(size: 22, weight: .semibold).monospacedDigit()
}

extension Color {
    static let kpSeparator = Color(nsColor: .separatorColor)
    static let kpControl = Color(nsColor: .controlBackgroundColor)
    static let kpWindow = Color(nsColor: .windowBackgroundColor)
}

enum Spacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
}

enum Radius {
    static let control: CGFloat = 6
    static let group: CGFloat = 10
}

/// 行高刻度（§3）：可点击行 ≥40；两行行 ≥48（推荐 52）；只读数据行 28–32。
enum RowHeight {
    static let data: CGFloat = 28
    static let interactive: CGFloat = 40
    static let twoLine: CGFloat = 48
    static let preferredTwoLine: CGFloat = 52
}

// MARK: - 环境检查（侧栏入口与总览告警共用）

/// 仅投影现有诊断与心跳；两个展示位置不各自请求核心或推导另一套健康状态。
struct EnvironmentHealth {
    let engineStatus: EngineStatusResponse?
    let engineError: String?
    let doctor: DoctorResponse?
    let doctorRunning: Bool

    enum Alert: Identifiable {
        case engineError(String)
        case heartbeat
        case check(DoctorCheck)
        case diagnosis

        var id: String {
            switch self {
            case .engineError: return "engine-error"
            case .heartbeat: return "heartbeat"
            case .check(let check): return "check-\(check.name)"
            case .diagnosis: return "diagnosis"
            }
        }
    }

    var checks: [DoctorCheck] { doctor?.checks ?? [] }
    var issues: [DoctorCheck] { checks.filter { $0.skipped != true && $0.ok != true } }
    var passedCount: Int { checks.filter { $0.skipped != true && $0.ok == true }.count }
    var needsAttention: Bool { doctor != nil && (doctor?.ok != true || checks.isEmpty || !issues.isEmpty) }
    var engineHealthy: Bool { engineStatus?.instances.contains { $0.active == true } == true }
    var engineTitle: String {
        engineStatus == nil ? "正在读取引擎状态…" : engineHealthy ? "引擎心跳正常" : "引擎心跳未确认"
    }
    var doctorTitle: String {
        if doctorRunning { return "正在诊断…" }
        guard doctor != nil else { return "尚未诊断 · 点击在线诊断检查环境" }
        if !issues.isEmpty { return "\(issues.count) 项检查需处理" }
        if needsAttention { return "诊断结果未确认，请重新检查" }
        let skipped = checks.filter { $0.skipped == true }.count
        if passedCount == 0 { return "\(skipped) 项未检查" }
        return "\(passedCount) 项检查通过" + (skipped > 0 ? " · \(skipped) 项未检查" : "")
    }
    var doctorIcon: String {
        if doctorRunning { return "clock" }
        if doctor == nil { return "stethoscope" }
        if needsAttention { return "exclamationmark.triangle" }
        return passedCount > 0 ? "checkmark.circle" : "minus.circle"
    }
    var issueCount: Int {
        DashboardHeadline.environmentIssueCount(
            engineError: engineError != nil, engineStatusKnown: engineStatus != nil,
            engineHealthy: engineHealthy, doctorIssueCount: issues.count, doctorNeedsAttention: needsAttention)
    }
    var alerts: [Alert] {
        var result: [Alert] = []
        if let engineError { result.append(.engineError(engineError)) }
        if engineStatus != nil && !engineHealthy { result.append(.heartbeat) }
        result.append(contentsOf: issues.map { .check($0) })
        if needsAttention && issues.isEmpty { result.append(.diagnosis) }
        return result
    }
}

struct EnvironmentDiagnoseButton: View {
    @EnvironmentObject private var model: AppViewModel

    var body: some View {
        Button(model.doctorRunning ? "检测中…" : "在线诊断") { Task { await model.runDoctorOnline() } }
            .font(.kpLabel)
            .controlSize(.small)
            .disabled(model.doctorRunning || model.busy)
    }
}

struct EnvironmentAlertRow: View {
    let alert: EnvironmentHealth.Alert

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                .foregroundStyle(isError ? Color.kpRed : Color.kpOrange)
                .frame(width: Spacing.l)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title).font(.kpBody).foregroundStyle(.primary)
                if let detail {
                    Text(detail).font(.kpLabel).foregroundStyle(Color.kpSecondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
    }

    private var isError: Bool { if case .engineError = alert { return true }; return false }
    private var title: String {
        switch alert {
        case .engineError(let error): return error
        case .heartbeat: return "引擎心跳未确认"
        case .check(let check): return Labels.doctorCheck(check.name)
        case .diagnosis: return "诊断结果未确认，请重新检查"
        }
    }
    private var detail: String? {
        guard case .check(let check) = alert else { return nil }
        if check.name == "worktree_pool", let text = WorktreePoolText.summary(check.detail) { return text }
        return check.detail ?? "未提供检查结果，请重新诊断。"
    }
}

struct EnvironmentDetailsToggle: View {
    let count: Int
    @Binding var isExpanded: Bool

    var body: some View {
        Button { isExpanded.toggle() } label: {
            HStack(spacing: Spacing.s) {
                Text("详情 · 诊断 \(count) 项").font(.kpBody)
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.kpBody).accessibilityHidden(true)
            }
            .foregroundStyle(Color.kpSecondary)
            .padding(.horizontal, Spacing.l)
            .frame(minHeight: RowHeight.interactive)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "已展开" : "已折叠")
    }
}

struct EnvironmentHealthDetails: View {
    let checks: [DoctorCheck]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("诊断详情").font(.kpLabel.weight(.semibold)).foregroundStyle(Color.kpSecondary)
            ForEach(checks) { check in
                let unresolved = check.skipped != true && check.ok != true
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Image(systemName: icon(check))
                        .foregroundStyle(unresolved ? Color.kpOrange : Color.kpSecondary)
                        .frame(width: Spacing.l)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Spacing.s) {
                            Text(Labels.doctorCheck(check.name))
                            Spacer(minLength: Spacing.s)
                            Text(result(check))
                        }
                        Text(check.detail ?? "未提供详情").foregroundStyle(Color.kpSecondary)
                    }
                }
                .foregroundStyle(unresolved ? Color.primary : Color.kpSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.kpLabel)
        .textSelection(.enabled)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func icon(_ check: DoctorCheck) -> String {
        if check.skipped == true { return "minus.circle" }
        return check.ok == true ? "checkmark.circle" : "exclamationmark.triangle"
    }
    private func result(_ check: DoctorCheck) -> String {
        if check.skipped == true { return "未检查" }
        if check.ok == true { return "通过" }
        return check.ok == false ? "未通过" : "未确认"
    }
}

/// 由窗口根层绘制，避开 NavigationSplitView 对列的裁剪，也不使用带尾箭头的系统 popover。
struct EnvironmentCheckPanel: View {
    let health: EnvironmentHealth
    let detailsHeight: CGFloat
    let onClose: () -> Void
    @State private var detailsExpanded = false
    @FocusState private var closeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.m) {
                Text("环境检查").font(.kpSection)
                Spacer(minLength: Spacing.s)
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.kpLabel)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($closeFocused)
                .onKeyPress(.return) {
                    onClose()
                    return .handled
                }
                .help("关闭环境检查（Esc）")
                .accessibilityLabel("关闭环境检查")
            }
            .padding(Spacing.l)
            VStack(alignment: .leading, spacing: Spacing.s) {
                LabeledContent("调度引擎") {
                    Label(health.engineError == nil ? health.engineTitle : "引擎状态读取失败",
                          systemImage: "waveform.path.ecg")
                        .foregroundStyle(health.engineError != nil ? Color.kpRed : Color.primary)
                }
                if let error = health.engineError {
                    Text(error).font(.kpSmall).foregroundStyle(Color.kpRed)
                        .lineLimit(2).help(error).textSelection(.enabled)
                }
                ListRule()
                LabeledContent("环境诊断") {
                    Label(health.doctorTitle, systemImage: health.doctorIcon)
                        .foregroundStyle(health.needsAttention ? Color.kpOrange : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if health.issueCount > 0 {
                        Text("\(health.issueCount) 项环境告警").foregroundStyle(Color.kpOrange)
                    }
                    Spacer(minLength: 0)
                    EnvironmentDiagnoseButton()
                }
            }
            .font(.kpLabel)
            .padding(Spacing.m)
            .background(Color.kpControl, in: RoundedRectangle(cornerRadius: Radius.control))
            .padding(.horizontal, Spacing.m)
            .padding(.bottom, Spacing.m)
            if !health.checks.isEmpty {
                Divider()
                EnvironmentDetailsToggle(count: health.checks.count, isExpanded: $detailsExpanded)
                if detailsExpanded {
                    Divider()
                    ScrollView { EnvironmentHealthDetails(checks: health.checks) }
                        .frame(height: detailsHeight)
                }
            }
        }
        .background(Color.kpWindow, in: RoundedRectangle(cornerRadius: Radius.group))
        .overlay { RoundedRectangle(cornerRadius: Radius.group).strokeBorder(Color.kpSeparator, lineWidth: 1) }
        .clipShape(RoundedRectangle(cornerRadius: Radius.group))
        .onAppear { DispatchQueue.main.async { closeFocused = true } }
        .onExitCommand(perform: onClose)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("环境检查面板")
    }
}

/// 列表状态筛选共用外观；各页负责分类语义与查询范围。
struct StatusFilterOption: Identifiable {
    let id: String
    let title: String
    var count: Int? = nil
}

struct StatusFilterBar: View {
    @Binding var selection: String
    let options: [StatusFilterOption]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            picker.pickerStyle(.segmented).fixedSize()
            picker.pickerStyle(.menu)
        }
    }

    private var picker: some View {
        Picker("状态分类", selection: $selection) {
            ForEach(options) { option in
                Text(option.title + (option.count.map { "  \($0)" } ?? ""))
                    .tag(option.id)
            }
        }
        .labelsHidden()
        .accessibilityLabel("状态分类")
    }
}

/// 内容页的常驻标题与筛选区。较长的原生分段控件由 StatusFilterBar 自适应为菜单。
struct WorkspaceListHeader<Controls: View>: View {
    let title: String
    let icon: String
    let summary: String
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Image(systemName: icon).foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(title).font(.kpTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: Spacing.s)
                Text(summary).font(.kpLabel.monospacedDigit()).foregroundStyle(.secondary)
            }
            controls
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.kpWindow)
        .overlay(alignment: .bottom) { ListRule() }
    }
}

// MARK: - 中文映射

enum Labels {
    static func stage(_ key: String?) -> String {
        switch key {
        case "plan": return "规划"
        case "dispatch": return "派发"
        case "monitor": return "监控"
        case "review": return "评审"
        case "delivery": return "交付"
        case "intake": return "自动接收"
        case "done": return "完成"
        default: return key ?? "—"
        }
    }
    static func action(_ key: String?) -> String {
        guard let key = key else { return "—" }
        return AppViewModel.actionLabel(key)
    }

    static func kind(_ key: String?) -> String {
        switch key {
        case "plan-scan": return "计划扫描"
        case "plan": return "规划"
        case "dispatch": return "派发"
        case "monitor": return "监控"
        case "review": return "评审"
        case "delivery": return "交付"
        case "intake": return "自动接收"
        default: return key ?? "—"
        }
    }

    static func requestStatus(_ key: String?) -> String {
        switch key {
        case "queued": return "已排队"
        case "claimed": return "进行中"
        case "succeeded": return "成功"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "lost": return "失联"
        default: return key ?? "—"
        }
    }

    static func outcome(_ key: String?) -> String {
        switch key {
        case "claimed": return "已领取"
        case "succeeded": return "成功"
        case "failed": return "失败"
        case "needs_user": return "需人工"
        case "cancelled": return "已取消"
        default: return key ?? "—"
        }
    }

    static func sendState(_ key: String?) -> String {
        switch key {
        case "not_sent": return "未发送"
        case "unknown": return "发送不明"
        case "sent": return "已发送"
        default: return key ?? "—"
        }
    }

    static func planKind(_ key: String?) -> String {
        switch key {
        case "standard": return "标准"
        case "review_fix": return "评审修复"
        default: return key ?? "—"
        }
    }

    static func reviewConclusion(_ key: String?) -> String {
        switch key {
        case "pass": return "通过"
        case "changes_requested": return "需修改"
        case "blocked": return "受阻"
        default: return key ?? "—"
        }
    }

    /// 事件 kind 中文映射。与核心 `_EVENT_KIND_CN` 同口径（derive.py）；
    /// **未知 kind 必须原样返回**，不猜测、不折叠（§4.1「未知 kind 保留原值」）。
    static func eventKind(_ key: String?) -> String {
        switch key {
        // v2 §5.21.2 起与核心 _EVENT_KIND_CN 逐项对齐。
        case "task_created": return "任务创建"
        case "task_updated": return "任务信息更新"
        case "requirements_changed": return "需求指纹变化"
        case "kaneo_observed": return "远端状态观测"
        case "plan_published": return "计划发布"
        case "enqueued": return "请求入队"
        case "claimed": return "请求领取"
        case "heartbeat": return "执行心跳"
        case "status_change": return "任务状态变化"
        case "dispatch_prepared": return "派发准备"
        case "kaneo_transition": return "远端状态迁移"
        case "dispatch_sent": return "派发已发送"
        case "dispatch_failed": return "派发失败"
        case "reported": return "执行端汇报"
        case "review_registered": return "评审登记"
        case "review_repair_prepared": return "评审修复材料已准备"
        case "task_ai_action_started": return "AI 一次性处理已排队"
        case "task_ai_action_reviewed": return "AI 处理复审结果"
        case "review_supplemented": return "评审证据已补充"
        case "verification_checks_started": return "验证检查已开始"
        case "verification_checks_completed": return "验证检查已完成"
        case "fix_task_created": return "修复任务创建"
        case "resolved": return "处置决议"
        case "paused": return "自动推进暂停"
        case "unpaused": return "自动推进恢复"
        case "priority_changed": return "优先级调整"
        case "migrated": return "数据迁移"
        case "rechecked": return "重新校验"
        case "request_cancelled": return "请求取消"
        case "failed_request_dismissed": return "失败记录已移除"
        case "task_archived": return "任务归档"
        case "auto_archive_config_changed": return "自动归档设置已更新"
        case "task_trashed": return "任务移入回收站"
        case "task_restored": return "任务恢复"
        case "review_stage_recovered": return "评审阶段已恢复"
        case "review_result_cleared": return "旧评审结果已留存"
        case "task_reconnected": return "任务重新接入待规划"
        case "session_trashed": return "会话移入回收站"
        case "session_restored": return "会话恢复"
        case "task_purged": return "任务永久从列表移除"
        case "session_purged": return "会话永久从列表移除"
        case "plan_input_prepared": return "规划材料就绪"
        case "execution_question_opened": return "执行中提问"
        case "execution_question_answered": return "执行问题已回答"
        case "execution_question_closed": return "执行问题已关闭"
        case "execution_classification_corrected": return "执行分类已更正"
        case "execution_interruption_classified": return "执行中断状态已核对"
        case "plan_started": return "规划已排队"
        case "plan_ready": return "规划产出就绪"
        case "plan_needs_input": return "规划需要补充输入"
        case "plan_answers_submitted": return "规划答案已提交"
        case "execution_retry_requested": return "已确认沿用计划重新执行"
        case "engine_fix_started": return "自动补救轮开始"
        case "engine_fix_reverted": return "自动补救已撤回"
        case "branch_worktree_adopted": return "已收养任务分支工作树"
        case "model": return "执行模型选择"
        case "model_hint": return "执行模型配置建议"
        case "round_started": return "轮次启动"
        case "round_observe": return "观察者续接"
        case "round_start_failed": return "轮次启动失败"
        case "exec_config_updated": return "执行配置更新"
        case "review_config_updated": return "评审配置更新"
        case "planner_config_updated": return "规划配置更新"
        // v3 T5（§5.23.10）：Goal 报告完成判定留痕（核心同表逐项对齐）。
        case "goal_report_evaluated": return "Goal 报告完成判定"
        // 本地派生（无对应核心事件 kind）与兼容旧值。
        case "lost_detected": return "执行端失联"
        case "auto_confirm_skipped": return "跳过自动确认"
        case "automation_adopted": return "自动接收任务"
        case "automation_stopped": return "自动处理已停止"
        case "cost_recorded": return "运行成本登记"
        case "delivery_committed": return "分支改动已提交"
        case "delivery_pushed": return "交付分支已推送"
        case "fix_round_started": return "同任务修复轮开始"
        case "kaneo_comment_posted": return "PR 链接已回写"
        case "lost_request_released": return "失联观察请求已释放"
        case "pr_closed": return "PR 已关闭"
        case "pr_merged": return "PR 已合并"
        case "pr_opened": return "PR 已创建"
        case "requirements_accepted": return "已接受远端需求"
        default: return key ?? "—"
        }
    }

    /// §5.15.1 save_state 中文。
    static func saveState(_ key: String?) -> String {
        switch key {
        case "active": return "活跃"
        case "archived": return "已归档"
        case "trashed": return "回收站"
        case "purged": return "已永久移除"
        default: return key ?? "—"
        }
    }

    /// §5.15.5 会话状态中文。
    static func sessionState(_ key: String?) -> String {
        switch key {
        case "associated": return "已关联"
        case "pending": return "等待会话记录"
        case "unavailable": return "不可用"
        default: return key ?? "—"
        }
    }

    /// §5.15.5 连接状态中文（ok/degraded/unavailable；中断为本地派生）。
    static func sessionConnection(_ key: String?) -> String {
        switch key {
        case "ok": return "正常"
        case "degraded": return "每 2 秒增量"
        case "unavailable": return "会话读取失败"
        default: return key ?? "—"
        }
    }

    /// §5.15.5 消息类型中文。
    static func messageType(_ key: String?) -> String {
        switch key {
        case "user": return "用户"
        case "assistant": return "助手"
        case "tool_call": return "工具调用"
        case "tool_result": return "工具结果"
        case "command_output": return "命令输出"
        case "system": return "系统"
        default: return key ?? "—"
        }
    }

    static func doctorCheck(_ name: String) -> String {
        switch name {
        case "python": return "Python"
        case "python_runtime": return "内置 Python 运行时"
        case "db_writable": return "数据库可写"
        case "credentials": return "Kaneo 凭据"
        case "plan_root": return "Plan 根目录"
        case "repos_root": return "仓库根目录"
        case "state_root": return "状态目录"
        case "kaneo_ping": return "Kaneo 连通性"
        case "codex_planner": return "Codex 规划环境"
        case "gh": return "GitHub CLI"
        case "claude": return "Claude CLI"
        case "qoder": return "Qoder CLI"
        case "plus": return "Plus 连接"
        case "plus_fallback_model": return "Plus 备用模型"
        case "engine_lease": return "引擎租约"
        case "business_tick_fresh": return "调度心跳"
        case "attention_backlog": return "待处理积压"
        case "worktree_pool": return "工作树池"
        case "workspace": return "手动开发工作区"
        default: return name
        }
    }
}

// MARK: - 显示态样式（ui-spec §5 图标映射表）

struct StatusStyle {
    let icon: String
    let tone: StatusTone
    let label: String

    var color: Color { tone.color }
}

/// 状态色调：决定图标、圆点与徽标淡底颜色；徽标文字一律 `.primary`。夹具按 tone 断言，不比较 Color。
enum StatusTone {
    case blue, orange, red, green, gray

    var color: Color {
        switch self {
        case .blue: return .kpBlue
        case .orange: return .kpOrange
        case .red: return .kpRed
        case .green: return .kpGreen
        case .gray: return .kpGray
        }
    }
}

// 命名色板入口（Assets.xcassets 浅 / 深两套，取值见 ui-spec §3）。放在状态节内：
// 显示态夹具编译的切片从 StatusStyle 声明处开始，需要这些入口。
extension Color {
    static let kpBlue = Color("kpBlue")
    static let kpOrange = Color("kpOrange")
    static let kpRed = Color("kpRed")
    static let kpGreen = Color("kpGreen")
    static let kpGray = Color("kpGray")
    static let kpSecondary = Color("kpSecondary")
}

enum DisplayStatus {
    /// 接受 display_status 中文枚举或 task.status 英文值。
    static func style(_ status: String?) -> StatusStyle {
        switch status {
        case "待规划", "needs_plan":
            return StatusStyle(icon: "doc.badge.plus", tone: .gray, label: "待规划")
        case "规划中", "planning":
            return StatusStyle(icon: "doc.text.magnifyingglass", tone: .blue, label: "规划中")
        case "就绪", "ready":
            return StatusStyle(icon: "checkmark.circle", tone: .green, label: "就绪")
        // v2 §5：计划已发布但未授权执行（文字必须为「待确认执行」）。
        case "待确认执行":
            return StatusStyle(icon: "checkmark.circle", tone: .green, label: "待确认执行")
        // v2 §5：旧未授权 plan 请求（kind=plan 且无 manual_authorized）。
        case "等待确认材料":
            return StatusStyle(icon: "doc.badge.questionmark", tone: .orange, label: "等待确认材料")
        case "已排队", "queued":
            return StatusStyle(icon: "clock", tone: .blue, label: "已排队")
        case "派发中", "dispatching", "prepared", "submitting":
            return StatusStyle(icon: "paperplane", tone: .blue, label: "派发中")
        case "执行中", "running":
            return StatusStyle(icon: "play.circle", tone: .blue, label: "执行中")
        case "待评审":
            return StatusStyle(icon: "clock", tone: .orange, label: "待评审")
        case "评审中", "in_review":
            return StatusStyle(icon: "eye", tone: .orange, label: "评审中")
        case "阻塞":
            return StatusStyle(icon: "exclamationmark.triangle.fill", tone: .orange, label: "阻塞")
        case "失败":
            return StatusStyle(icon: "xmark.octagon.fill", tone: .red, label: "失败")
        case "修复会话待启动", "AI 处理待启动":
            return StatusStyle(icon: "clock", tone: .blue, label: status!)
        case "修复中", "AI 正在处理":
            return StatusStyle(icon: "wrench.and.screwdriver", tone: .blue, label: status!)
        case "修复后待复审", "处理后待复审":
            return StatusStyle(icon: "eye", tone: .orange, label: status!)
        case "等待二级任务完成", "待收尾校验":
            return StatusStyle(icon: "checklist", tone: .blue, label: status!)
        case "收尾校验受阻", "完成同步待确认":
            return StatusStyle(icon: "exclamationmark.triangle", tone: .orange, label: status!)
        case "待修复":
            return StatusStyle(icon: "exclamationmark.triangle", tone: .orange, label: "待修复")
        case "PR 已关闭":
            return StatusStyle(icon: "xmark.circle", tone: .gray, label: "PR 已关闭")
        case "评审通过 · 待合并", "评审通过 · 待交付", "交付中":
            return StatusStyle(icon: "checkmark.circle", tone: .blue, label: status!)
        case "需人工", "needs_user":
            return StatusStyle(icon: "exclamationmark.triangle", tone: .orange, label: "需人工")
        // 执行期提问分别显示等待回答与已提交等待接收。
        case "等待你回答":
            return StatusStyle(icon: "exclamationmark.circle", tone: .orange, label: "等待你回答")
        case "等待你在 Plus 中回答":
            return StatusStyle(icon: "exclamationmark.circle", tone: .orange, label: "等待你在 Plus 中回答")
        // 核心异常标签（exception.label）：图标按 severity 与 kind 决定，此处只给文字兜底样式。
        case "发送不明", "监控异常", "评审受阻", "需人工处理":
            return StatusStyle(icon: "exclamationmark.triangle.fill", tone: .orange, label: status!)
        case "等待执行端接收":
            return StatusStyle(icon: "clock", tone: .blue, label: "等待执行端接收")
        case "执行端失联", "lost":
            return StatusStyle(icon: "exclamationmark.triangle.fill", tone: .red, label: "执行端失联")
        case "已完成", "done":
            return StatusStyle(icon: "checkmark.circle", tone: .green, label: "已完成")
        case "已归档":
            return StatusStyle(icon: "archivebox", tone: .gray, label: "已归档")
        default:
            return StatusStyle(icon: "questionmark.circle", tone: .gray, label: status ?? "未知")
        }
    }

    /// Core supplies display_status; desktop never infers a lost execution from a local clock.
    static func effective(status: String?, displayStatus: String?, activeRequest: ActiveRequest?) -> String {
        displayStatus ?? "未提供"
    }

    static func effective(_ task: TaskSummary) -> String {
        if task.status != "done", let release = task.release, release.showsTaskStatus { return release.title }
        if task.status == "done", task.parentCloseout?.state == "completed" { return "已完成" }
        if let title = task.parentCloseout?.displayTitle { return title }
        if let exception = task.exception {
            return exceptionText(exception, waiting: waitingLabel(for: task))
        }
        if task.status == "done" { return task.displayStatus ?? "已完成" }
        if let delivery = deliveryStatus(phase: task.phase, conclusion: task.reviewSummary?.conclusion,
                                         delivery: task.delivery) { return delivery }
        return effective(status: task.status, displayStatus: task.displayStatus, activeRequest: task.activeRequest)
    }

    static func effective(_ task: TaskDetail) -> String {
        if task.status != "done", let release = task.release, release.showsTaskStatus { return release.title }
        if task.status == "done", task.parentCloseout?.state == "completed" { return "已完成" }
        if let title = task.parentCloseout?.displayTitle { return title }
        if let exception = task.exception {
            return exceptionText(exception, waiting: waitingLabel(for: task))
        }
        if task.status == "done" { return task.displayStatus ?? "已完成" }
        if let delivery = deliveryStatus(phase: task.phase, conclusion: task.reviewSummary?.conclusion,
                                         delivery: task.delivery) { return delivery }
        return effective(status: task.status, displayStatus: task.displayStatus, activeRequest: task.activeRequest)
    }

    /// 行内徽标：文字与 effective 同源；只有文字来自异常分支时，图标与颜色才按 severity / kind 决定。
    static func badge(for task: TaskSummary) -> (text: String, style: StatusStyle) {
        let text = effective(task)
        guard let exception = task.exception,
              text == exceptionText(exception, waiting: waitingLabel(for: task)) else {
            return (text, style(text))
        }
        return (text, exceptionStyle(exception, text: text))
    }

    static func badge(for task: TaskDetail) -> (text: String, style: StatusStyle) {
        let text = effective(task)
        guard let exception = task.exception,
              text == exceptionText(exception, waiting: waitingLabel(for: task)) else {
            return (text, style(text))
        }
        return (text, exceptionStyle(exception, text: text))
    }

    /// 异常分支文字：review_rejected 保持「待修复」；开放提问优先；否则取核心 label，旧核心缺 label 时按 failed 兜底。
    private static func exceptionText(_ exception: TaskException, waiting: String?) -> String {
        if exception.kind == "review_rejected" { return "待修复" }
        if let waiting { return waiting }
        if let label = exception.label, !label.isEmpty { return label }
        return exception.isFailed ? "失败" : "阻塞"
    }

    /// 图标与颜色只看 severity 与 kind（ui-spec §5）：failed 红色叉；执行端失联红色实心三角；其余橙色实心三角。
    /// 开放提问与待修复沿用各自的状态样式；核心新增标签落入橙色三角，不落入灰色问号。
    private static func exceptionStyle(_ exception: TaskException, text: String) -> StatusStyle {
        if exception.isFailed { return StatusStyle(icon: "xmark.octagon.fill", tone: .red, label: text) }
        if exception.kind == "executor_lost" {
            return StatusStyle(icon: "exclamationmark.triangle.fill", tone: .red, label: text)
        }
        switch text {
        case "等待你回答", "等待你在 Plus 中回答", "等待执行端接收", "待修复":
            return style(text)
        default:
            return StatusStyle(icon: "exclamationmark.triangle.fill", tone: .orange, label: text)
        }
    }

    /// 列表行：开放提问只读 execution_question 的 state 与 answerable，与详情同一判定。
    static func waitingLabel(for task: TaskSummary) -> String? {
        guard task.readOnly != true, task.exception?.kind == "manual_block",
              let question = task.executionQuestion, question.state == "open" else { return nil }
        return question.answerable == false ? "等待你在 Plus 中回答" : "等待你回答"
    }

    /// 详情：只有 manual_block 才把开放提问作为异常文字；其余异常保留核心标签，提问另在头部次要徽标出现。
    static func waitingLabel(for detail: TaskDetail) -> String? {
        guard detail.exception?.kind == "manual_block" else { return nil }
        return questionLabel(detail)
    }

    /// 详情开放提问词（不看异常种类）：不可答 → 在 Plus 中回答；已提交给 Codex → 等待执行端接收；其余 → 等待你回答。
    static func questionLabel(_ detail: TaskDetail) -> String? {
        guard detail.readOnly != true, let question = detail.currentInputQuestion,
              question.state == "open" else { return nil }
        if !question.answerable { return "等待你在 Plus 中回答" }
        if question.source == "codex" && question.delivery == "accepted" { return "等待执行端接收" }
        return "等待你回答"
    }

    private static func deliveryStatus(phase: String?, conclusion: String?, delivery: TaskDeliveryView?) -> String? {
        guard phase == "delivery", conclusion == "pass" else { return nil }
        if let delivery, delivery.mode == "pr" {
            if delivery.hasRecordedPRMerge { return "交付中" }
            if delivery.prState?.uppercased() == "CLOSED" { return "PR 已关闭" }
            return "评审通过 · 待合并"
        }
        return "评审通过 · 待交付"
    }
}

enum ReleasePresentation {
    static func tone(_ release: TaskRelease) -> StatusTone {
        if release.isFailed { return .red }
        if release.isBlocked { return .orange }
        return release.isPublished ? .green : .blue
    }
    static func color(_ release: TaskRelease) -> Color { tone(release).color }
    static func style(_ release: TaskRelease) -> StatusStyle {
        let icon = release.isFailed ? "xmark.octagon.fill" : release.isBlocked ? "exclamationmark.triangle" : release.isPublished ? "checkmark.circle" : "shippingbox"
        return StatusStyle(icon: icon, tone: tone(release), label: release.title)
    }
}

// MARK: - 状态徽章（图标 + 文字双编码：图标着色，文字 .primary，淡底圆角 6）

struct StatusBadge: View {
    let text: String
    let style: StatusStyle
    @Environment(\.colorScheme) private var colorScheme

    init(status: String?) {
        let s = DisplayStatus.style(status)
        self.init(text: s.label, style: s)
    }

    init(text: String, style: StatusStyle) {
        self.text = text
        self.style = style
    }

    /// 任务行与详情头部：文字与样式同源，取自 DisplayStatus.badge。
    init(task: TaskSummary) {
        let badge = DisplayStatus.badge(for: task)
        self.init(text: badge.text, style: badge.style)
    }

    init(task: TaskDetail) {
        let badge = DisplayStatus.badge(for: task)
        self.init(text: badge.text, style: badge.style)
    }

    var body: some View {
        Label {
            Text(text)
                .font(.kpSmall)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: style.icon)
                .foregroundStyle(style.color)
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(style.color.opacity(colorScheme == .dark ? 0.20 : 0.14), in: RoundedRectangle(cornerRadius: Radius.control))
        .accessibilityLabel("状态：\(text)")
    }
}

/// 无底色的状态标签（ui-spec §3）：图标着令牌色，文字 `.primary`。
/// 只用于详情头部；任务列表行把图标与文字拆成两列，直接取 `DisplayStatus.badge`。其余处仍用 `StatusBadge`。
struct StatusLabel: View {
    let text: String
    let style: StatusStyle
    let emphasized: Bool

    init(text: String, style: StatusStyle, emphasized: Bool = false) {
        self.text = text
        self.style = style
        self.emphasized = emphasized
    }

    init(status: String?, emphasized: Bool = false) {
        let s = DisplayStatus.style(status)
        self.init(text: s.label, style: s, emphasized: emphasized)
    }

    init(task: TaskDetail, emphasized: Bool = false) {
        let badge = DisplayStatus.badge(for: task)
        self.init(text: badge.text, style: badge.style, emphasized: emphasized)
    }

    var body: some View {
        Label {
            Text(text)
                .font(emphasized ? Font.kpLabel.weight(.semibold) : Font.kpLabel)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: style.icon)
                .foregroundStyle(style.color)
        }
        .accessibilityLabel("状态：\(text)")
    }
}

/// 请求 kind 图标（协议未规定，取语义化 SF Symbols）。
struct KindBadge: View {
    let kind: String?

    private var icon: String {
        switch kind {
        case "plan-scan": return "magnifyingglass"
        case "plan": return "doc.text"
        case "dispatch": return "paperplane"
        case "monitor": return "play.circle"
        case "review": return "checkmark.circle"
        default: return "questionmark.circle"
        }
    }

    var body: some View {
        Label(Labels.kind(kind), systemImage: icon)
            .font(.kpSmall)
            .foregroundStyle(Color.kpSecondary)
            .accessibilityLabel("类型：\(Labels.kind(kind))")
    }
}

// MARK: - 顶部横幅（离线 / 读取失败）

struct BannerView: View {
    let banner: AppViewModel.Banner
    let stale: Bool
    let onRetry: () -> Void

    private var isOffline: Bool {
        if case .offline = banner { return true }
        return false
    }

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: isOffline ? "wifi.slash" : "exclamationmark.triangle.fill")
                .foregroundStyle(isOffline ? Color.kpOrange : Color.kpRed)
                .accessibilityHidden(true)
            Text(banner.message)
                .font(.kpBody)
                .lineLimit(2)
            if stale {
                Text("可能已过期")
                    .font(.kpSmall)
                    .foregroundStyle(Color.kpSecondary)
            }
            Spacer()
            Button("重试", action: onRetry)
                .accessibilityLabel("重试读取")
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .background(Color.kpControl)
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - 成功确认 toast

struct ToastView: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "checkmark")
            .font(.kpBody)
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
            .background(Color.kpControl, in: Capsule())
            .overlay(Capsule().stroke(Color.kpSeparator))
            .accessibilityElement(children: .combine)
    }
}

// MARK: - 详情分组区块

/// 区段标题 15pt 半粗（ui-spec §3），区块内间距 8/12。
struct DetailSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(title)
                .font(.kpSection)
            VStack(alignment: .leading, spacing: Spacing.s) {
                content
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 只围成组的数据区（圆角 10、控件底色），由 FieldRow 组成；行间 Divider 由调用方放置。不围每一行。
struct FieldGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            content
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.kpControl, in: RoundedRectangle(cornerRadius: Radius.group))
    }
}

/// 分组面板（ui-spec §3，对齐设计画板）：控件底、1pt 描边、圆角 10。区段标题放在面板外面；
/// 行与行之间的细线由调用方在两行之间放 `ListRule`（最后一行之后不放）。总览、复盘、项目页与问答选项共用。
struct GroupPanel<Content: View>: View {
    private let background: Color
    private let border: Color
    private let content: Content

    init(background: Color = .kpControl, border: Color = .kpSeparator,
         @ViewBuilder content: () -> Content) {
        self.background = background
        self.border = border
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .clipShape(RoundedRectangle(cornerRadius: Radius.group))
        .overlay(RoundedRectangle(cornerRadius: Radius.group).strokeBorder(border, lineWidth: 1))
    }
}

/// 详情里的补充资料。标题行负责展开，内容里的复制和跳转保持独立。
struct DetailDisclosureStyle: DisclosureGroupStyle {
    let systemImage: String
    var itemCount: Int? = nil

    func makeBody(configuration: Configuration) -> some View {
        GroupPanel(background: Color.kpSecondary.opacity(0.06), border: Color.kpSeparator.opacity(0.6)) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: Spacing.s) {
                    Image(systemName: systemImage)
                        .foregroundStyle(Color.kpSecondary)
                        .frame(width: Spacing.l)
                        .accessibilityHidden(true)
                    configuration.label
                        .font(.kpBody.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Spacing.s)
                    if let itemCount {
                        Text("\(itemCount) 条")
                            .font(.kpLabel.monospacedDigit())
                            .foregroundStyle(Color.kpSecondary)
                    }
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.kpSmall.weight(.semibold))
                        .foregroundStyle(Color.kpSecondary)
                        .frame(width: Spacing.m)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, Spacing.l)
                .frame(maxWidth: .infinity, minHeight: RowHeight.interactive)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "已展开" : "已折叠")
            if configuration.isExpanded {
                ListRule()
                configuration.content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.l)
            }
        }
    }
}

/// 通栏竖向 1pt 细线，用于面板内的分格（显式宽度，不依赖外层栈方向）。
struct VerticalRule: View {
    var body: some View {
        Rectangle()
            .fill(Color.kpSeparator)
            .frame(width: 1)
            .accessibilityHidden(true)
    }
}

/// 标签 + 值行（标签 11pt 次要色，值 13pt 可选中复制）。
struct FieldRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value?.isEmpty == false ? value! : "—"
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Text(label)
                .font(.kpSmall)
                .foregroundStyle(Color.kpSecondary)
                .frame(width: 96, alignment: .trailing)
            Text(value)
                .font(.kpBody)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 加载 / 空态

struct LoadingView: View {
    var body: some View {
        VStack(spacing: Spacing.m) {
            ProgressView()
            Text("正在读取…")
                .font(.kpBody)
                .foregroundStyle(Color.kpSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - NSWorkspace / 剪贴板

enum Workspace {
    /// 打开 http(s) URL 或本地路径。
    static func open(_ ref: String?) {
        guard let ref, !ref.isEmpty else { return }
        if let url = URL(string: ref), let scheme = url.scheme, scheme.hasPrefix("http") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: (ref as NSString).expandingTildeInPath))
        }
    }

    static func reveal(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(
            [URL(fileURLWithPath: (path as NSString).expandingTildeInPath)])
    }

    static func openDirectory(of path: String?) {
        guard let path, !path.isEmpty else { return }
        var isDir: ObjCBool = false
        let expanded = (path as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            NSWorkspace.shared.open(URL(fileURLWithPath: expanded, isDirectory: true))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expanded)])
        }
    }

    static func copy(_ text: String?) {
        guard let text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - §5.15.5 会话连接状态徽标（图标 + 文字双编码）

/// 连接展示态：协议 ok/degraded/unavailable + 本地派生「连接中断，重连中」。
enum SessionConnectionDisplay: String {
    case ok
    case degraded
    case interrupted
    case unavailable

    init(connection: SessionConnection?, interrupted: Bool) {
        if interrupted {
            self = .interrupted
        } else if connection?.isUnavailable == true {
            self = .unavailable
        } else if connection?.isDegraded == true {
            self = .degraded
        } else {
            self = .ok
        }
    }

    var icon: String {
        switch self {
        case .ok, .degraded: return "dot.radiowaves.left.and.right"
        case .interrupted: return "wifi.slash"
        case .unavailable: return "exclamationmark.triangle"
        }
    }

    var color: Color {
        switch self {
        case .ok: return Color.kpSecondary
        case .degraded: return Color.kpOrange
        case .interrupted, .unavailable: return Color.kpRed
        }
    }

    var label: String {
        switch self {
        case .ok: return "正常"
        case .degraded: return "每 2 秒增量"
        case .interrupted: return "连接中断，重连中"
        case .unavailable: return "会话读取失败"
        }
    }
}

/// 连接状态徽标（§5 映射表：图标 + 文字同时出现）。
struct SessionConnectionBadge: View {
    let display: SessionConnectionDisplay
    var detail: String?

    var body: some View {
        Label {
            Text(display.label)
                .foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: display.icon)
                .foregroundStyle(display.color)
        }
        .font(.kpSmall)
        .help(detail ?? display.label)
        .accessibilityLabel("连接状态：\(display.label)")
    }
}

// MARK: - NSAlert 二次确认（AppKit 互操作，§6 危险操作）

/// 协议要求的 NSAlert 形态确认框（移入回收站 / 恢复带勾选）。
enum Alerts {
    /// 通用确认：标题 + 正文 + 确认/取消。
    @MainActor
    static func confirm(title: String,
                        message: String,
                        confirmLabel: String = "确定",
                        destructive: Bool = false,
                        onConfirm: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = destructive ? .critical : .warning
        alert.addButton(withTitle: confirmLabel)
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            onConfirm()
        }
    }

    /// §4.6 移入回收站确认：正文必须写明「移入本地回收站，不影响 Kaneo」。
    @MainActor
    static func confirmTrash(title: String, onConfirm: @escaping () -> Void) {
        confirm(title: title,
                message: "将任务移入本地回收站，不影响 Kaneo；可随时恢复。"
                    + "不会删除 Kaneo 任务、计划文件、报告或执行会话。",
                confirmLabel: "移入回收站",
                destructive: true,
                onConfirm: onConfirm)
    }

    /// §4.5 恢复确认：默认暂停自动推进，勾选「恢复自动推进」→ resume_auto=true。
    @MainActor
    static func confirmRestore(title: String, onConfirm: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "恢复后默认暂停自动推进，需手动「恢复自动推进」。"
        alert.alertStyle = .warning
        let checkbox = NSButton(checkboxWithTitle: "同时恢复自动推进", target: nil, action: nil)
        checkbox.state = .off
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        checkbox.frame = NSRect(x: 0, y: 0, width: 320, height: 26)
        container.addSubview(checkbox)
        alert.accessoryView = container
        alert.addButton(withTitle: "恢复")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            onConfirm(checkbox.state == .on)
        }
    }
}

// MARK: - 搜索高亮

extension AttributedString {
    /// 大小写不敏感命中高亮（会话消息搜索用）。
    static func highlighted(_ text: String, query: String) -> AttributedString {
        guard !query.isEmpty else { return AttributedString(text) }
        let needle = query.lowercased()
        let haystack = text.lowercased()
        var result = AttributedString()
        var cursor = text.startIndex
        var searchStart = haystack.startIndex
        while let found = haystack.range(of: needle,
                                         range: searchStart..<haystack.endIndex) {
            var head = AttributedString(String(text[cursor..<found.lowerBound]))
            result.append(head)
            var hit = AttributedString(String(text[found]))
            hit.backgroundColor = Color.accentColor.opacity(0.25)
            result.append(hit)
            cursor = found.upperBound
            searchStart = found.upperBound
        }
        if cursor < text.endIndex {
            result.append(AttributedString(String(text[cursor...])))
        }
        return result
    }
}

// MARK: - v2 §5.21.1 请求关注态徽标（attention_state）

enum AttentionState {
    /// actionable→需处理 / historical→历史 / informational→记录（图标+文字）。
    static func style(_ state: String?) -> StatusStyle {
        switch state {
        case "actionable":
            return StatusStyle(icon: "exclamationmark.circle", tone: .orange, label: "需处理")
        case "historical":
            return StatusStyle(icon: "clock", tone: .gray, label: "历史")
        case "informational":
            return StatusStyle(icon: "info.circle", tone: .gray, label: "记录")
        default:
            return StatusStyle(icon: "questionmark.circle", tone: .gray, label: state ?? "—")
        }
    }
}

// MARK: - v2 §5.20 永久移除确认文案（固定，不得改写）

enum PurgeText {
    /// confirmationDialog 固定文案（ui-spec §4.5/§4.6/§6）。
    static let confirmMessage = "永久从列表移除；保留历史记录与文件，不释放磁盘空间。"
    /// 按钮/动作名。
    static let actionTitle = "永久从列表移除"
}

// MARK: - JSONValue 详情展开（运行记录 / 请求详情用）

extension JSONValue {
    /// 可读多行文本：对象/数组按缩进展开，叶子用单行 text。
    var pretty: String {
        var lines: [String] = []
        Self.render(self, indent: 0, into: &lines)
        return lines.joined(separator: "\n")
    }

    private static func render(_ value: JSONValue, indent: Int, into lines: inout [String]) {
        let pad = String(repeating: "  ", count: indent)
        switch value {
        case .object(let dict):
            if dict.isEmpty { lines.append(pad + "{}"); return }
            for key in dict.keys.sorted() {
                let child = dict[key] ?? .null
                switch child {
                case .object(let sub) where !sub.isEmpty:
                    lines.append(pad + key + ":")
                    render(child, indent: indent + 1, into: &lines)
                case .array(let items) where !items.isEmpty:
                    lines.append(pad + key + ":")
                    render(child, indent: indent + 1, into: &lines)
                default:
                    lines.append(pad + key + ": " + child.text)
                }
            }
        case .array(let items):
            if items.isEmpty { lines.append(pad + "[]"); return }
            for item in items {
                switch item {
                case .object, .array:
                    lines.append(pad + "-")
                    render(item, indent: indent + 1, into: &lines)
                default:
                    lines.append(pad + "- " + item.text)
                }
            }
        default:
            lines.append(pad + value.text)
        }
    }
}

// 自动化失败的展示词表；可用性始终由核心 allowed_actions 决定。
enum AutomationPresentation {
    static let revertMessage = "恢复本轮验证待处理、退还一次自动补救、不重新执行、不改本轮工作树"
    static let replanMessage = "将从目标分支新建工作树，本轮改动不会带入"
    static let verificationSupplementMessage = "沿用原计划、原工作树和已有冲突解决结果，只补充验证及正式报告。会调用本次处理固化配置的模型并产生费用。"
    static let continuedVerificationSupplementMessage = "保留已有实现和当前工作树，先核对原验证日志；证据不足时只运行原计划的验证并补齐正式报告。不会重新实施整份计划；需要修改代码时会停止并说明原因。会调用当前执行设置中的模型并产生费用。"
    static let continuedImplementationRetryMessage = "沿用原计划和当前工作树，保留已有改动，启动新的执行轮次进行修复和验证。这次允许修改代码，会调用当前执行设置中的模型并产生费用。"
    static func verificationRetryLabel(supplement: Bool) -> String {
        supplement ? "补齐验证报告…" : "让 Plus 重新执行并验证"
    }
    static func dismissLabel(stage: String?, failureCode: String?, automatic: Bool) -> String {
        let review = stage == "review" || failureCode == "review_blocked" || failureCode == "review_backend_unsupported"
        return review ? (automatic ? "转为人工评审" : "清除评审阻塞")
            : (automatic ? "转为人工处理" : "清除阻塞标记")
    }

    static func title(_ code: String?) -> String? {
        switch code {
        case "verification_unconfirmed": return "验证结果待确认"
        case "fix_rounds_exhausted": return "修复轮已用完"
        case "auto_budget_exceeded": return "超出自动处理预算"
        case "automation_stopped": return "项目自动处理已关闭"
        case "verification_environment_failure": return "Plus 验证环境未就绪"
        case "verification_identity_unconfirmed": return "验证身份待核对"
        case "fix_branch_unavailable": return "无法同分支修复"
        case "branch_exists": return "任务分支已存在"
        case "delivery_base_unknown": return "PR 目标分支不存在"
        case "delivery_blocked_files", "delivery_commit_failed": return "提交受阻"
        case "review_blocked", "review_backend_unsupported": return "Review 受阻"
        case "branch_diverged", "gh_unavailable", "pr_closed": return "PR 交付受阻"
        case "no_changes": return "执行未产生改动"
        case "remote_conflict": return "远端需求或状态已变化"
        case "execution_failed": return "执行失败"
        case "execution_followup_required": return "待补充材料或决定"
        case "execution_interrupted": return "执行已中断"
        default: return nil
        }
    }
    static func explanation(_ code: String?) -> String? {
        switch code {
        case "execution_interrupted": return "原执行轮次因 App 关闭而结束，已有成果与原答案保留。继续任务请确认沿用计划重新执行，新轮次会再次调用模型。"
        case "execution_followup_required": return "请先补齐所列材料、测试条件或决定。已有成果和原执行记录会保留；需要模型继续时，再确认沿用计划重新执行。"
        case "verification_unconfirmed": return "Plus 验证证据尚未完整确认。已有证据可重新核验；报告缺项时，需由 Plus 补齐验证及正式报告。请按当前可用操作继续。"
        case "fix_rounds_exhausted": return "自动修复轮数已达上限；再修一轮将开启新的预算段。"
        case "auto_budget_exceeded": return "自动处理的时长或成本已达上限；再修一轮将开启新的预算段。"
        case "automation_stopped": return "请先重新开启项目自动处理，再继续修复。"
        case "verification_identity_unconfirmed": return "计划、工作树或执行轮次身份无法确认。请重新核验原轮次证据；身份未确认前不能启动新的 Plus 执行轮次。"
        case "verification_environment_failure": return "请检查 Plus 执行环境的 JDK、SDK 或设备。若为旧版 Pilot 本机阻塞，可先重新核对原轮次证据；证据不足时让 Plus 重新执行并验证。"
        case "fix_branch_unavailable": return "本轮改动在独立工作树，无法同分支修复"
        case "branch_exists": return "请检查已有任务分支及工作树，再重新准备分支。"
        case "delivery_base_unknown": return "请在项目与仓库配置中选择 origin 上存在的 PR 目标分支，再重新准备分支。"
        case "delivery_blocked_files", "delivery_commit_failed": return "请查看提交失败证据，处理文件或仓库问题后重新提交。"
        case "review_backend_unsupported": return "请把 Review 后端改为 Plus、Claude、Codex 或 Qoder 后重试。"
        case "review_blocked": return "请查看 Review 证据并处理阻塞，再重新 Review。"
        case "branch_diverged", "gh_unavailable", "pr_closed": return "请检查分支、GitHub CLI 或 PR 状态，处理后继续交付。"
        case "no_changes": return "执行未产生可提交改动；可重新规划、登记完成或转为人工处理。"
        case "remote_conflict": return "请查看 Kaneo 当前需求和状态；继续或重新规划即表示接受当前远端内容。"
        default: return nil
        }
    }
    static func resumeLabel(_ code: String?, stage: String? = nil) -> String {
        switch code {
        case "verification_environment_failure": return "重新核对原轮次证据"
        case "fix_branch_unavailable": return "重新验证本轮"
        case "execution_failed", "execution_followup_required", "execution_interrupted": return "重新执行（沿用计划）"
        case "dispatch_failed" where stage == "dispatch": return "重新执行（沿用计划）"
        case "fix_rounds_exhausted", "auto_budget_exceeded", "automation_stopped": return "再修一轮"
        case "branch_exists", "delivery_base_unknown": return "重新准备分支"
        case "delivery_blocked_files", "delivery_commit_failed": return "重新提交"
        case "review_blocked", "review_backend_unsupported": return "重新 Review"
        default: return "继续"
        }
    }
    static func active(_ automation: TaskAutomationView?) -> Bool {
        automation != nil && automation?.manualTakeover != true
    }
}

/// Highlight only the phase supplied by core, without inferring completed stages.
struct PhaseStepperView: View {
    let phase: String?
    let condition: String?
    /// 概览只需要步进高亮，条件由调用方按需显示；自动化工作台保持默认的说明行。
    var showsCaption = true
    /// 核心 failure_stage（plan|dispatch|monitor|review|delivery）；仅 needs-you 时用于高亮。
    var failureStage: String? = nil

    /// 流水线八步，顺序固定（2026-11-01 起总览不再画迷你进度条，只剩下面的步进使用）。
    static let steps = ["plan", "dispatch", "observe", "verdict", "commit", "review", "delivery", "done"]

    /// 高亮步骤：needs-you 按 failure_stage 映射到流水线步骤；其余阶段高亮同名步骤；无 failure_stage 时不高亮。
    static func currentStep(phase: String?, failureStage: String?) -> String? {
        guard phase == "needs-you" else { return phase }
        switch failureStage {
        case "plan": return "plan"
        case "dispatch": return "dispatch"
        case "monitor": return "observe"
        case "review": return "review"
        case "delivery": return "delivery"
        default: return nil
        }
    }

    static func title(_ phase: String) -> String {
        switch phase {
        case "plan": return "规划"
        case "dispatch": return "派发"
        case "observe": return "执行"
        case "verdict": return "验证"
        case "commit": return "提交"
        case "intake": return "接收"
        case "needs-you": return "需要你"
        case "review": return "评审"
        case "delivery": return "交付"
        case "done": return "完成"
        default: return phase
        }
    }
    static func conditionTitle(_ value: String) -> String {
        switch value {
        case "wanted": return "等待规划"
        case "drafting": return "规划中"
        case "ready": return "计划就绪"
        case "confirmed": return "已确认"
        case "submitting": return "提交中"
        case "running": return "执行中"
        case "observing": return "观察中"
        case "checking": return "验证中"
        case "unconfirmed": return "待确认"
        case "committing": return "提交中"
        case "reviewing": return "评审中"
        case "repairing": return "修复中"
        case "syncing": return "同步交付"
        case "merged": return "已合并"
        case "blocked": return "需处理"
        default: return value
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            FlowRow(spacing: Spacing.xs, lineSpacing: Spacing.xs) {
                ForEach(Self.steps, id: \.self) { step in
                    let isCurrent = Self.currentStep(phase: phase, failureStage: failureStage) == step
                    HStack(spacing: Spacing.xs) {
                        if phase == "needs-you", isCurrent {
                            Circle().fill(Color.kpOrange).frame(width: 6, height: 6)
                        }
                        Text(Self.title(step))
                            .font(.kpLabel.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color.primary : Color.kpSecondary)
                    }
                    .padding(.horizontal, Spacing.s)
                    .padding(.vertical, Spacing.xs)
                    .background(isCurrent ? Color.accentColor.opacity(0.16) : Color.clear, in: Capsule())
                    .accessibilityLabel(isCurrent ? "当前阶段，\(Self.title(step))" : Self.title(step))
                }
            }
            if showsCaption {
                Text("阶段：\(phase.map(Self.title) ?? "未提供") · 条件：\(condition.map(Self.conditionTitle) ?? "未提供")")
                    .font(.kpSmall).foregroundStyle(Color.kpSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - recheck 结果

struct ExecutionStatusCheckTarget: Identifiable {
    let taskID: String
    let runID: String
    var id: String { "\(taskID)/\(runID)" }
}

/// 只读核验面板；结果绑定打开时的任务与轮次，关闭后在途响应失效。
struct ExecutionStatusCheckView: View {
    let target: ExecutionStatusCheckTarget
    var onViewSession: (() -> Void)?
    var onContinued: (() -> Void)?
    @EnvironmentObject private var model: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var result: ExecutionStatusCheckResponse?
    @State private var error: String?
    @State private var checking = false
    @State private var continuing = false
    @State private var continuationConfirmation: ExecutionContinuationCandidate?
    @State private var continuationResult: ExecutionContinuationResponse?
    @State private var requestID = UUID()

    @State private var showsEvidence = false

    var body: some View {
        VStack(spacing: 0) {
            CheckSheetHeader(title: "执行状态核验", task: model.taskTitle(for: target.taskID))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    if continuing || checking {
                        ProgressView(continuing ? "正在接续并安排证据核对…" : "正在核对本轮执行状态…")
                            .controlSize(.small).frame(maxWidth: .infinity, minHeight: 112)
                    } else if let error {
                        CheckSummary(title: result == nil ? "状态未确认" : "接续结果待确认",
                                     icon: "exclamationmark.circle", color: .kpOrange, detail: error)
                    } else if let continuationResult {
                        CheckSummary(title: "正在接续已有成果", icon: "clock", color: .kpBlue,
                                     detail: continuationResult.detail)
                    } else if let result {
                        resultContent(result)
                    }
                }.padding(Spacing.l).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack(spacing: Spacing.s) {
                Button("重新核验") { Task { await check() } }
                    .disabled(checking || continuing || model.busy)
                if let onViewSession {
                    Button("查看执行会话") { dismiss(); onViewSession() }
                        .disabled(continuing)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if let candidate = result?.continuation, result?.state == "finished",
                   continuationResult == nil, error == nil {
                    Button("核对成果并继续") { continuationConfirmation = candidate }
                        .buttonStyle(.borderedProminent)
                        .disabled(checking || continuing || model.busy)
                }
            }.padding(.horizontal, Spacing.l).padding(.vertical, Spacing.m)
        }
        .background(Color.kpWindow)
        .frame(width: 540, height: 440)
        .task(id: target.id) { await check() }
        .confirmationDialog("核对成果并继续？", isPresented: Binding(
            get: { continuationConfirmation != nil },
            set: { if !$0 { continuationConfirmation = nil } }
        ), titleVisibility: .visible) {
            if let candidate = continuationConfirmation {
                Button("核对成果并继续") {
                    continuationConfirmation = nil
                    Task { await continueExecution(candidate) }
                }
            }
            Button("取消", role: .cancel) { continuationConfirmation = nil }
        } message: {
            Text("确认同一 Plus 会话中的后续轮次属于本任务，接续已有成果并核对验证证据。保留原失败记录，不再次发送执行指令；证据不足时会提示另行补齐验证。")
        }
        .onDisappear { requestID = UUID(); continuationConfirmation = nil }
    }

    private func resultContent(_ result: ExecutionStatusCheckResponse) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            CheckSummary(title: result.label, icon: result.symbol, color: statusColor(result.state),
                         detail: result.summary)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("下一步").font(.kpLabel.weight(.semibold))
                Text(result.nextStep).font(.kpBody).textSelection(.enabled)
                if result.state == "finished" {
                    Text(result.continuation == nil ? "本次未确认可接续的成果。" : "验证证据通过后才进入评审。")
                        .font(.kpLabel).foregroundStyle(.secondary)
                }
            }
            if let failure = result.originalFailure, !failure.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("原失败记录").font(.kpLabel.weight(.semibold))
                    Text(failure).font(.kpLabel).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if !result.checks.isEmpty {
                DisclosureGroup("核验依据", isExpanded: $showsEvidence) {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        ForEach(result.checks) { item in
                            Label {
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    Text(item.label).font(.kpBody.weight(.medium))
                                    Text(item.detail).font(.kpLabel).foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            } icon: {
                                Image(systemName: item.state == "confirmed" ? "checkmark.circle" : "questionmark.circle")
                                    .foregroundStyle(item.state == "confirmed" ? Color.secondary : Color.kpOrange)
                                    .accessibilityLabel(item.state == "confirmed" ? "已确认" : "待核对")
                            }
                        }
                    }
                }
                .disclosureGroupStyle(DetailDisclosureStyle(systemImage: "list.bullet.clipboard", itemCount: result.checks.count))
            }
            HStack(spacing: Spacing.s) {
                if let backend = result.backend { Text(RoleBackend.shortLabel(backend)) }
                Text("核验于 \(TimeFormat.fullString(result.checkedAt))")
            }.font(.kpSmall).foregroundStyle(.secondary)
        }
    }

    private func statusColor(_ state: String) -> Color {
        switch state {
        case "running": return .kpBlue
        case "finished": return .kpGreen
        case "failed", "aborted": return .kpRed
        case "not_started": return .kpSecondary
        default: return .kpOrange
        }
    }

    @MainActor
    private func check() async {
        guard !checking, !continuing else { return }
        let request = UUID()
        requestID = request
        checking = true
        result = nil
        error = nil
        continuationResult = nil
        continuationConfirmation = nil
        defer { if requestID == request { checking = false } }
        do {
            let response = try await model.client.run("check-execution-status",
                payload: ["task_id": target.taskID, "run_id": target.runID], timeout: 30,
                as: ExecutionStatusCheckResponse.self)
            guard !Task.isCancelled, requestID == request else { return }
            guard response.taskId == target.taskID, response.runId == target.runID else {
                throw CoreError.badOutput("核验结果与当前任务或轮次不匹配，请关闭面板并刷新任务。")
            }
            result = response
        } catch {
            guard !Task.isCancelled, requestID == request else { return }
            self.error = error.coreMessage
        }
    }

    @MainActor
    private func continueExecution(_ candidate: ExecutionContinuationCandidate) async {
        guard !checking, !continuing, !model.busy, result?.state == "finished",
              result?.continuation == candidate else { return }
        let request = UUID()
        requestID = request
        continuing = true
        error = nil
        defer { if requestID == request { continuing = false } }
        var failure: String?
        let response = await model.continueExecution(taskID: target.taskID, runID: target.runID,
            candidate: candidate, onError: { failure = $0 })
        guard !Task.isCancelled, requestID == request else { return }
        if let failure {
            error = failure
            return
        }
        guard let response else { return }
        if response.status == "starting" {
            continuationResult = response
        } else {
            dismiss()
            onContinued?()
        }
    }
}

private struct CheckSheetHeader: View {
    let title: String
    let task: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(.kpTitle).accessibilityAddTraits(.isHeader)
            Text(task).font(.kpLabel).foregroundStyle(.secondary).lineLimit(2).help(task)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.l).padding(.vertical, Spacing.m)
    }
}

private struct CheckSummary: View {
    let title: String
    let icon: String
    let color: Color
    let detail: String?

    var body: some View {
        GroupPanel {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: icon).font(.kpTitle).foregroundStyle(color)
                    .frame(width: 28, height: 28)
                    .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.control))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(title).font(.kpSection).accessibilityAddTraits(.isHeader)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.kpBody).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.frame(minHeight: 28, alignment: .leading)
            }.padding(Spacing.m)
        }
    }
}

struct RecheckResultView: View {
    let result: RecheckResponse
    let taskTitle: String
    var onViewRelease: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    private var style: (String, Color) {
        switch result.conclusion {
        case .blocked, .issues: return ("exclamationmark.circle.fill", .kpOrange)
        case .waiting: return ("clock.fill", .kpBlue)
        case .ready, .checked: return ("checkmark.circle", .kpGreen)
        case .incomplete, .unknownGate: return ("questionmark.circle", .kpOrange)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            CheckSheetHeader(title: "重新校验结果", task: taskTitle)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    CheckSummary(title: result.conclusion.rawValue, icon: style.0, color: style.1,
                                 detail: summaryDetail)
                    if let gate = result.mergeGate, result.conclusion == .issues || result.conclusion == .incomplete {
                        FieldRow("PR 合并条件", gate.detail ?? "尚无结果")
                    }
                    ForEach(RecheckCheck.Group.allCases, id: \.self) { group in
                        let items = (result.checks ?? []).filter { $0.name != "pr_merge_gate" && $0.group == group }
                        if !items.isEmpty || (group == .remote && result.kaneoStatus != nil) {
                            RecheckGroupView(group: group, items: items, kaneoStatus: result.kaneoStatus)
                        }
                    }
                }.padding(Spacing.l).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if result.mergeGate != nil, let onViewRelease {
                    Button("查看 PR 状态", action: onViewRelease)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(.horizontal, Spacing.l).padding(.vertical, Spacing.m)
        }
        .background(Color.kpWindow)
        .frame(width: 540, height: 440)
    }

    private var summaryDetail: String? {
        switch result.conclusion {
        case .blocked, .waiting, .ready, .unknownGate: return result.mergeGate?.detail
        case .issues: return nil
        case .incomplete: return "当前回执缺少校验结果。"
        case .checked: return nil
        }
    }
}

private struct RecheckGroupView: View {
    let group: RecheckCheck.Group
    let items: [RecheckCheck]
    let kaneoStatus: String?
    @State private var expanded = false

    private var needsAttention: Bool { items.contains { $0.ok != true } }

    private var summary: String {
        if needsAttention { return "需核对" }
        if group == .remote, let status = kaneoStatus {
            return TaskOverviewTabView.kaneoStatusTitle(status)
        }
        if group == .materials, items.allSatisfy({ $0.detail == "match" }) { return "一致" }
        if group == .materials { return "已核对 \(items.count) 项" }
        return "\(items.count) 项"
    }

    var body: some View {
        GroupPanel {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: Spacing.s) {
                    Text(group.rawValue).font(.kpBody.weight(.semibold))
                    Spacer()
                    Text(summary).font(.kpLabel)
                        .foregroundStyle(needsAttention ? Color.kpOrange : Color.secondary)
                    if !items.isEmpty {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.kpSmall).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, Spacing.m)
                .frame(minHeight: RowHeight.interactive).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(items.isEmpty)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if expanded || item.ok != true {
                    ListRule()
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Image(systemName: item.ok == true ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(item.ok == true ? Color.secondary : Color.kpOrange)
                            .accessibilityLabel(item.ok == true ? "已核对" : "需核对")
                        Text(item.label).font(.kpLabel.weight(.medium))
                        Spacer(minLength: Spacing.s)
                        Text(detail(for: item)).font(.kpLabel).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }.padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
                }
            }
        }
    }

    private func detail(for item: RecheckCheck) -> String {
        switch item.detail {
        case "match": return "一致"
        case "changed": return "内容已变化"
        case "missing/changed": return "文件缺失或内容已变化"
        case let value? where item.name == "remote_status": return TaskOverviewTabView.kaneoStatusTitle(value)
        default: return item.detail ?? "尚无明细"
        }
    }
}
