import Foundation

extension Error { var coreMessage: String { localizedDescription } }

@main
struct EngineSupervisorFixtures {
    /// 手动开发（protocol §5.35.5）：旧核心没有这一段，或这一段读不出来，都不影响自动任务的收件箱。
    private static func checkManualDecoding() throws {
        func manual(_ json: String) throws -> ManualTrack? {
            try JSONDecoder.kaneo.decode(AttentionResponse.self, from: Data("{\"items\":[]\(json)}".utf8)).manual
        }
        let older = try manual(""), malformed = try manual(#","manual":{"configured":"yes"}"#)
        precondition(older == nil && malformed == nil)
    }

    /// 收件箱里的手动分组、设置页读到的开关，以及写回后的变化，都走真实解码和真实命令形状。
    @MainActor private static func checkManualTrack(_ client: CoreClient, _ supervisor: EngineSupervisor) async throws {
        try checkManualDecoding()
        let manual = try await client.run("attention-list", as: AttentionResponse.self).manual!
        precondition(supervisor.manualTrack?.items == manual.items, "supervisor publishes the same manual section")
        precondition(manual.configured && manual.todo.count == manual.counts.todo
                     && manual.todo.count + manual.trials.count + manual.leftovers.count == manual.items.count)
        precondition(manual.todo.first?.caption == "Harbor · 下一步 · 指定模型 sonnet"
                     && manual.todo.first?.detail == "SPEC 已确认 · 待安排实现")
        precondition(manual.trials.map(\.caption) == ["Harbor · 最小修复 · 轻量档", "Lantern · 严格质量 · 完整档"])
        precondition(manual.leftovers.first?.waitText == nil && manual.trials.first?.waitText == "2 天")

        // 项目编号带下划线：解码字典键不能套用 snake_case 转换。
        let hidden = try await client.run("workspace-view", as: WorkspaceViewResponse.self)
        precondition(hidden.snapshot?.visibility["manual_orchard"]?.visible == false && hidden.config.linksFile != nil)
        _ = try await client.run("set-workspace-config", payload: ["visible": ["manual_orchard": true]])
        _ = try await client.run("workspace-scan")
        let shown = try await client.run("attention-list", as: AttentionResponse.self).manual!
        precondition(shown.trials.last?.triageText == "未分流", "a record without triage says so")
        _ = try await client.run("set-workspace-config", payload: ["links_file": NSNull()])
        let off = try await client.run("workspace-view", as: WorkspaceViewResponse.self)
        await supervisor.refresh()
        precondition(!off.configured && off.snapshot == nil && off.config.linksFile == nil)
        precondition(supervisor.manualTrack?.configured == false && supervisor.manualTrack?.items.isEmpty == true)
    }

    @MainActor static func main() async throws {
        let path = ProcessInfo.processInfo.environment["KANPILOT_CORE"]!
        let mode = CommandLine.arguments[1]
        let client = CoreClient(location: CoreLocation(path: path, usesPython: true))
        let supervisor = EngineSupervisor(client: client)
        let foreign = Process()
        if mode == "external" {
            foreign.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            foreign.arguments = ["python3", path, "engine-run", "--json", "{}"]
            foreign.standardOutput = FileHandle.nullDevice
            try foreign.run()
            for _ in 0..<100 {
                if try await client.run("engine-status", as: EngineStatusResponse.self).instances.contains(where: { $0.active == true }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { if foreign.isRunning { foreign.terminate(); foreign.waitUntilExit() } }
        supervisor.start()
        if mode == "failure" {
            for _ in 0..<160 {
                if supervisor.restartFailures >= 2 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            precondition(supervisor.restartFailures >= 2, "failed engine must retry with backoff")
            precondition(supervisor.error?.contains("秒后重试") == true)
        } else {
            for _ in 0..<160 {
                await supervisor.refresh()
                if supervisor.engineStatus?.instances.contains(where: { $0.active == true }) == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            precondition(supervisor.engineStatus?.instances.contains(where: { $0.active == true }) == true, "engine must be running")
            let inbox = try await client.run("attention-list", as: AttentionResponse.self)
            precondition(supervisor.attentionItems.map(\.attentionId) == inbox.items.map(\.attentionId), "menu and inbox must share exact snapshot")
            let tasks = try await client.run("list-tasks", as: ListTasksResponse.self).tasks ?? []
            precondition(Set(tasks.filter(\.needsAttention).map(\.taskId)) == Set(inbox.items.map(\.taskId)))
            precondition(tasks.contains(where: { $0.phase == "delivery" && $0.condition == "syncing" }))
            try await checkManualTrack(client, supervisor)
            let firstLease = supervisor.engineStatus?.instances.first?.leaseExpiresAt
            try await Task.sleep(for: .seconds(2))
            await supervisor.refresh()
            precondition(supervisor.engineStatus?.instances.first?.leaseExpiresAt != firstLease, "healthy fake must renew its lease")
            let verification = try await client.run("get-task", payload: ["task_id": "auto-verification_unconfirmed"], as: GetTaskResponse.self).task
            precondition(verification.allowedActions?.contains("run_verification_checks") != true)
            precondition(verification.allowedActions?.contains("retry_verification") == true)
            precondition(verification.runId != nil && verification.planSha256 != nil && verification.planPath != nil, "visible verification action needs frozen identity")
            precondition(verification.executionRound?.runId == verification.runId && verification.executionRound?.backend == "pi_desktop")
            let plan = try await client.run("get-plan", payload: ["task_id": verification.taskId, "expected_plan_sha256": verification.planSha256!])
            precondition(plan["plan_sha256"] as? String == verification.planSha256)
            precondition((plan["markdown"] as? String)?.contains("```verify") == true)
            do {
                _ = try await client.run("run-verification-checks", payload: ["task_id": verification.taskId,
                    "operation_id": UUID().uuidString, "expected_execution_run_id": verification.runId!,
                    "expected_plan_sha256": verification.planSha256!])
                preconditionFailure("Pilot must reject local verification")
            } catch CoreError.exited(_, _, let code) { precondition(code == "conflict") }
            let retry = try await client.run("resolve", payload: ["task_id": verification.taskId,
                "action": "retry_verification", "expected_execution_run_id": verification.runId!])
            precondition(retry["task_status"] as? String == "ready")
            let queued = try await client.run("get-task", payload: ["task_id": verification.taskId], as: GetTaskResponse.self).task
            precondition(queued.planSha256 == verification.planSha256 && queued.runId == nil,
                         "new Plus round retains the confirmed plan")
            // Requests remain queued; supervisor must never start an old stage directly.
            supervisor.runPlanner()
            await supervisor.refresh()
            if mode == "external" {
                precondition(supervisor.engineStatus?.instances.count == 1)
                precondition(supervisor.engineStatus?.instances.first?.pid == foreign.processIdentifier)
            }
            let mappings = try await client.run("get-project-mappings", as: ProjectMappingsResponse.self)
            let project = mappings.items!.first!
            precondition(mappings.items?.allSatisfy { $0.engineMode == "live" } == true,
                         "all projects use the new engine")
            let saved = try await client.run("set-project-engine-mode", payload: ["project_id": project.projectId, "expected_revision": mappings.revision])
            let updated = try await client.run("get-project-mappings", as: ProjectMappingsResponse.self)
            precondition(updated.items?.first(where: { $0.projectId == project.projectId })?.engineMode == "live")
            for retiredMode in ["legacy", "shadow"] {
                do {
                    _ = try await client.run("set-project-engine-mode", payload: ["project_id": project.projectId, "engine_mode": retiredMode, "expected_revision": saved["revision"]!])
                    preconditionFailure("retired project mode must be rejected")
                } catch CoreError.exited(_, _, let code) { precondition(code == "bad_request") }
            }
            do {
                _ = try await client.run("set-project-engine-mode", payload: ["project_id": project.projectId, "engine_mode": "live", "expected_revision": mappings.revision])
                preconditionFailure("stale config revision must fail")
            } catch CoreError.exited(_, _, let code) { precondition(code == "conflict") }
            do {
                _ = try await client.run("set-project-verify-env", payload: ["project_id": project.projectId, "verify_env": ["TOKEN": "fixture-only"], "expected_revision": saved["revision"]!])
                preconditionFailure("credential env must be rejected")
            } catch CoreError.exited(_, _, let code) { precondition(code == "bad_request") }
        }
        let stopped = await withCheckedContinuation { continuation in
            supervisor.stop { continuation.resume(returning: $0) }
        }
        precondition(stopped, "owned engine must stop cleanly")
        let after = try await client.run("engine-status", as: EngineStatusResponse.self)
        if mode == "external" {
            precondition(foreign.isRunning, "app exit must leave external engine alive")
        } else {
            precondition(!after.instances.contains(where: { $0.active == true }), "owned engine must be stopped")
        }
        print("engine supervisor \(mode): passed")
    }
}
