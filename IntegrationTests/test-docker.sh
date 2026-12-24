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
    --tmpfs /workspaces/team/mounted ubuntu:22.04 sleep 120)
docker --host "$host" exec "$container" /bin/sh -ec '
    mkdir -p /workspaces/team/.repo/.codex/log /workspaces/team/mounted/.codex/log \
        /root/.codex/log /tmp/codex/job/.cursor/rules
    echo fixture > /workspaces/team/.repo/.codex/log/example
    echo excluded > /workspaces/team/mounted/.codex/log/example
    echo instruction > /tmp/codex/job/.cursor/rules/team.mdc
    echo data > /root/.codex/log/one
    ln /root/.codex/log/one /root/.codex/log/two
'
"$work/check" "$container" "$(command -v docker)"
