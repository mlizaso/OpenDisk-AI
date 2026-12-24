#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
host=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
case "$host" in unix:///*) ;; *) echo "A local Docker engine is required." >&2; exit 1 ;; esac
work=$(mktemp -d)
container=
cleanup() {
    if [ -n "$container" ]; then docker --host "$host" stop -t 1 "$container" >/dev/null; fi
    rm -f "$work/check"
    rmdir "$work"
}
trap cleanup EXIT

swiftc -parse-as-library OpenDisk/Models/AIInventory.swift OpenDisk/Services/DockerAIService.swift \
    IntegrationTests/DockerScan.swift -o "$work/check"
container=$(docker --host "$host" run --pull=never --rm -d --network none \
    --workdir /app/team --tmpfs /app/team/mounted --tmpfs /workspaces/team/mounted \
    --tmpfs /tmp/jobs/mounted --tmpfs /root/.codex/tmp/mounted --tmpfs /root/.codex/sessions/shared \
    --tmpfs /app/team/repo/.claude/projects/shared \
    --tmpfs /root/.openclaw/agents/shared \
    --env HF_HOME=/app --env TORCH_HOME=/opt/models/pt \
    --env COPILOT_HOME=/app/team --env OPENCLAW_STATE_DIR=/app/team/ --env VLLM_CACHE_ROOT=/app/team \
    --env OLLAMA_MODELS=/app/team/ --env HF_HUB_CACHE=/app/team --tmpfs /app/team/models--mounted \
    --env XDG_DATA_HOME=/opt/data ubuntu:22.04 sleep 120)
docker --host "$host" exec "$container" /bin/sh -ec '
    invalid=$(printf "\377")
    results=/app/team/repo/.claude/projects/other/01234567-89ab-cdef-0123-456789abcdef/tool-results
    editor=/root/.vscode-server/data/User/workspaceStorage/abc
    mkdir -p "$editor/chatSessions" "$editor/GitHub.copilot-chat/transcripts" /root/.copilot/history-session-state/session
    echo fixture > "$editor/chatSessions/chat.json"
    echo fixture > "$editor/GitHub.copilot-chat/transcripts/log"
    echo unrelated > "$editor/state.vscdb"
    cursor=/root/.cursor-server/data/User
    mkdir -p "$cursor/workspaceStorage/abc/chatSessions" "$cursor/globalStorage/rooveterinaryinc.roo-cline/tasks/task"
    echo fixture > "$cursor/workspaceStorage/abc/chatSessions/log"
    echo fixture > "$cursor/globalStorage/rooveterinaryinc.roo-cline/tasks/task/chat.json"
    echo unrelated > "$cursor/globalStorage/other.json"
    echo fixture > /root/.copilot/history-session-state/session/events.jsonl
    echo fixture > /root/.copilot/session-store.db-wal
    remote=/app/team/repo/.vscode-server-insiders/data/User/workspaceStorage/id
    mkdir -p "$remote/chatEditingSessions" /root/.codex/tmp/training/checkpoints /root/.codex/tmp/local
    echo fixture > /root/.codex/tmp/local/output
    echo excluded > /root/.codex/tmp/mounted/output
    echo fixture > "$remote/chatEditingSessions/session"
    echo unrelated > "$remote/state.vscdb"
    echo weights > /root/.codex/tmp/training/checkpoints/final.GGUF
    mkdir -p /root/.codex/sessions/run/checkpoints
    echo fixture > /root/.codex/sessions/run/messages.jsonl
    echo excluded > /root/.codex/sessions/shared/transcript.jsonl
    echo excluded > /app/team/repo/.claude/projects/shared/transcript.jsonl
    main=/root/.openclaw/agents/main
    agent=/app/team/repo/.openclaw/agents/work
    mkdir -p "$main/sessions" "$main/agent" "$agent/agent" /root/.openclaw/agents/shared/sessions
    echo fixture > "$main/sessions/chat.jsonl"
    echo fixture > "$main/agent/openclaw-agent.sqlite"
    echo fixture > "$agent/agent/openclaw-agent.sqlite-wal"
    echo excluded > "$agent/agent/unrelated.gguf"
    echo excluded > /root/.openclaw/agents/shared/sessions/remote.jsonl
    mkdir -p /app/team/agents/team/sessions /app/team/torch_compile_cache /app/team/session-state/task
    echo fixture > /app/team/agents/team/sessions/chat.jsonl
    echo fixture > /app/team/session-state/task/events.jsonl
    echo fixture > /app/team/session-store.db
    echo included-in-cache > /app/team/torch_compile_cache/weights.gguf
    echo excluded > /app/team/agents/team/unrelated.safetensors
    echo weights > /root/.codex/sessions/run/checkpoints/trained.SAFETENSORS
    mkdir -p /workspaces/team/.repo/.codex/log /workspaces/team/mounted/.codex/log \
        "/workspaces/team/.bad-$invalid/.codex/log" \
        /app/team/.codex /app/team/repo/.codex/log /app/team/.hidden/.claude \
        /app/team/blobs /app/team/manifests /app/team/models--demo/.codex/log \
        "$results" /app/team/repo/.github /app/team/repo/.build \
        /app/team/mounted/.codex/log /app/team/node_modules/repo/.codex/log \
        /src/client/.claude /code/lib /app/hub /opt/models/pt/hub/checkpoints /opt/data/opencode/log \
        /tmp/jobs/local/worktrees /tmp/jobs/local/scratch /tmp/jobs/mounted/worktrees /tmp/jobs/mounted/scratch \
        /root/.codex/log /tmp/codex/job/.cursor/rules /root/.cache/huggingface/hub/.locks
    echo fixture > /tmp/jobs/local/scratch/output
    echo excluded > /tmp/jobs/mounted/scratch/output
    echo fixture > /app/hub/models--demo
    echo excluded > /app/token
    echo fixture > /root/.cache/huggingface/hub/.locks/lock
    mkdir -p /root/.cache/llama.cpp /root/.cache/modelscope/hub/models/team \
        /root/.cache/modelscope/hub/datasets /app/assets
    echo fixture > /root/.cache/llama.cpp/model.gguf
    echo fixture > /root/.cache/modelscope/hub/models/team/weights.safetensors
    echo fixture > /root/.cache/modelscope/hub/datasets/chunk
    echo unrelated > /root/.cache/modelscope/metadata
    echo fixture > /app/assets/archive
    echo fixture > /opt/models/pt/hub/checkpoints/model.pt
    echo fixture > /opt/data/opencode/log/run
    echo excluded > /opt/data/opencode/auth.json
    echo fixture > /app/team/.codex/history.jsonl
    echo fixture > /app/team/blobs/weights
    echo fixture > /app/team/manifests/model
    echo fixture > /app/team/models--demo/.codex/log/inside
    echo excluded > /app/team/models--mounted/weights
    echo unrelated > /app/team/models--file
    echo fixture > /app/team/repo/.codex/log/run
    echo weights > /app/team/repo/standalone.gguf
    echo weights > /app/team/repo/weights.SAFETENSORS
    echo unrelated > /app/team/repo/manifest.safetensors.json
    echo excluded > /app/team/mounted/ignored.safetensors
    ln -s /app/team/repo/standalone.gguf /app/team/repo/linked.gguf
    echo included-in-store > /app/team/models--demo/shard.safetensors
    echo fixture > /app/team/repo/.github/copilot-instructions.md
    echo fixture > /app/team/repo/Package.swift
    echo fixture > /app/team/repo/.build/build.db
    mkdir -p /src/python/.github/prompts /src/python/.ruff_cache /src/python/.mypy_cache /src/plain/.ruff_cache
    echo fixture > /src/python/.github/prompts/task.prompt.md
    echo fixture > /src/python/pyproject.toml
    echo fixture > /src/python/.ruff_cache/weights.gguf
    echo fixture > /src/python/.mypy_cache/index
    echo unrelated > /src/plain/pyproject.toml
    echo unrelated > /src/plain/.ruff_cache/weights.gguf
    echo fixture > "$results/output.jsonl"
    echo fixture > "$results/output.txt"
    echo fixture > /app/team/.hidden/.claude/history.jsonl
    mkdir -p /app/team/.backup/archived_sessions/run /app/team/.backup/tmp/local \
        /src/assistant/projects/demo /src/assistant/file-history/restore /code/exports
    echo fixture > /app/team/.backup/state_5.sqlite-shm
    echo fixture > /app/team/.backup/archived_sessions/run/chat.jsonl
    echo excluded > /app/team/.backup/auth.json
    echo included-in-scratch > /app/team/.backup/tmp/local/checkpoint.gguf
    echo fixture > /src/assistant/history.jsonl
    echo fixture > /src/assistant/projects/demo/session.jsonl
    echo fixture > /src/assistant/file-history/restore/file
    echo fixture > /code/exports/opencode.db-journal
    echo unrelated > /code/exports/other.db
    echo unrelated > /code/exports/session-store.db
    echo excluded > /app/team/mounted/.codex/log/run
    echo excluded > /app/team/node_modules/repo/.codex/log/run
    echo excluded > /app/team/node_modules/repo/hidden.gguf
    echo fixture > /src/client/.claude/history.jsonl
    echo fixture > /code/lib/.aider.chat.history.md
    ln -s /src /app/team/alias
    echo unsupported > "/workspaces/team/.bad-$invalid/.codex/log/example"
    echo fixture > /workspaces/team/.repo/.codex/log/example
    echo excluded > /workspaces/team/mounted/.codex/log/example
    echo instruction > /tmp/codex/job/.cursor/rules/team.mdc
    echo data > /root/.codex/log/one
    ln /root/.codex/log/one /root/.codex/log/two
'
"$work/check" "$container" "$(command -v docker)"
