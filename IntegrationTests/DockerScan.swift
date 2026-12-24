import Foundation

// Run the production CLI protocol against only the disposable container created by test-docker.sh.
@main
struct DockerScan {
    static func main() async {
        let target = AITarget(id: CommandLine.arguments[1], name: "fixture", image: "ubuntu:22.04")
        let service = DockerAIService(executable: URL(fileURLWithPath: CommandLine.arguments[2]))
        for deep in [false, true] {
            let report = await service.scan(target, deep: deep)
            var expected: Set<String> = [
                "/tmp/codex/job", "/root/.codex/log/one", "/root/.codex/log/two",
                "/app/team/.codex/history.jsonl", "/app/team/repo/.codex/log/run",
                "/app/team/blobs", "/app/team/manifests", "/app/team/models--demo",
                "/app/team/repo/.claude/projects/other/01234567-89ab-cdef-0123-456789abcdef/tool-results",
                "/app/team/repo/.build", "/root/.cache/huggingface/hub/.locks",
                "/root/.cache/llama.cpp/model.gguf", "/app/assets",
                "/root/.cache/modelscope/hub/models/team", "/root/.cache/modelscope/hub/datasets",
                "/src/client/.claude/history.jsonl", "/code/lib/.aider.chat.history.md",
                "/src/python/.ruff_cache", "/src/python/.mypy_cache",
                "/tmp/jobs/local/scratch", "/app/hub/models--demo",
                "/opt/models/pt/hub/checkpoints/model.pt", "/opt/data/opencode/log/run",
                "/root/.vscode-server/data/User/workspaceStorage/abc/chatSessions",
                "/root/.vscode-server/data/User/workspaceStorage/abc/GitHub.copilot-chat/transcripts",
                "/root/.cursor-server/data/User/workspaceStorage/abc/chatSessions",
                "/root/.cursor-server/data/User/globalStorage/rooveterinaryinc.roo-cline/tasks/task",
                "/root/.copilot/history-session-state/session", "/root/.copilot/session-store.db-wal",
                "/root/.codex/tmp/training", "/root/.codex/tmp/local",
                "/root/.codex/sessions/run/messages.jsonl",
                "/root/.openclaw/agents/main/sessions", "/root/.openclaw/agents/main/agent/openclaw-agent.sqlite",
                "/app/team/repo/.openclaw/agents/work/agent/openclaw-agent.sqlite-wal",
                "/app/team/agents/team/sessions", "/app/team/torch_compile_cache",
                "/app/team/session-state/task", "/app/team/session-store.db",
            ]
            if deep {
                expected.insert("/workspaces/team/.repo/.codex/log/example")
                expected.insert("/app/team/.hidden/.claude/history.jsonl")
                expected.insert("/app/team/.backup/state_5.sqlite-shm")
                expected.insert("/app/team/.backup/archived_sessions/run/chat.jsonl")
                expected.insert("/app/team/.backup/tmp/local")
                expected.insert("/src/assistant/history.jsonl")
                expected.insert("/src/assistant/projects/demo/session.jsonl")
                expected.insert("/src/assistant/file-history/restore")
                expected.insert("/code/exports/opencode.db-journal")
                expected.insert("/app/team/repo/standalone.gguf")
                expected.insert("/app/team/repo/weights.SAFETENSORS")
                expected.insert("/app/team/repo/.vscode-server-insiders/data/User/workspaceStorage/id/chatEditingSessions")
                expected.insert("/root/.codex/sessions/run/checkpoints/trained.SAFETENSORS")
            }
            let standalone = report.items.filter { $0.tool == "Standalone models" }
            let links = report.items.filter { $0.path.hasPrefix("/root/.codex/log/") }
            func coveredOnce(_ path: String, _ state: AICoverage.State) -> Bool {
                report.coverage.filter { $0.path == path && $0.state == state }.count == 1
            }
            let unsupported = report.warnings.filter { $0.contains("UTF-8") }
            guard unsupported.count == (deep ? 1 : 0), report.warnings == unsupported,
                  report.items.count == expected.count,
                  Set(report.items.map(\.path)) == expected,
                  standalone.count == (deep ? 3 : 0),
                  standalone.allSatisfy({ $0.kind == .models && $0.bytes > 0 }),
                  standalone.filter({ $0.project == "repo" }).count == (deep ? 2 : 0),
                  report.items.allSatisfy({ $0.protection != nil && $0.fingerprint.isEmpty }),
                  report.items.contains(where: { $0.path == "/app/team/blobs" && $0.tool == "Ollama" }),
                  report.items.contains(where: { $0.path == "/app/team/models--demo" && $0.tool == "Hugging Face" }),
                  report.items.filter({ $0.tool == "OpenClaw" && $0.bytes > 0 }).count == 4,
                  report.items.contains(where: { $0.path == "/app/team/torch_compile_cache" && $0.tool == "vLLM" }),
                  coveredOnce("/workspaces/team/mounted", .excluded), coveredOnce("/app/team/mounted", .excluded),
                  coveredOnce("/app/team/models--mounted", .excluded),
                  coveredOnce("/tmp/jobs/mounted", .excluded),
                  coveredOnce("/root/.codex/tmp/mounted", .excluded),
                  coveredOnce("/root/.codex/sessions/shared", .excluded),
                  coveredOnce("/app/team/repo/.claude/projects/shared", .excluded),
                  coveredOnce("/root/.openclaw/agents/shared", .excluded),
                  coveredOnce("/app/team", .checked), coveredOnce("/app/team/repo", .checked),
                  coveredOnce("/app/team/alias", .excluded),
                  let first = links.first, first.bytes > 0, AIAllocation(links).total(links) == first.bytes else {
                print("Unexpected inventory for deep=\(deep)", report)
                exit(EXIT_FAILURE)
            }
        }
        print("Linux quick and deep scans passed.")
    }
}
