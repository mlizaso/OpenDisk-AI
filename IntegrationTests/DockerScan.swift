import Foundation

// Run the production CLI protocol against only the disposable container created by test-docker.sh.
@main
struct DockerScan {
    static func main() async {
        let target = AITarget(id: CommandLine.arguments[1], name: "fixture", image: "ubuntu:22.04")
        let service = DockerAIService(executable: URL(fileURLWithPath: CommandLine.arguments[2]))
        let nested = "/workspaces/team/.repo/.codex/log/example"
        for deep in [false, true] {
            let report = await service.scan(target, deep: deep)
            var expected: Set<String> = ["/tmp/codex/job", "/root/.codex/log/one", "/root/.codex/log/two"]
            if deep { expected.insert(nested) }
            let links = report.items.filter { $0.path.hasPrefix("/root/") }
            guard report.warnings.isEmpty, report.items.count == expected.count,
                  Set(report.items.map(\.path)) == expected,
                  report.items.allSatisfy({ $0.protection != nil && $0.fingerprint.isEmpty }),
                  report.coverage.contains(where: { $0.path == "/workspaces/team/mounted" && $0.state == .excluded }),
                  let first = links.first, first.bytes > 0, AIAllocation(links).total(links) == first.bytes else {
                print("Unexpected inventory for deep=\(deep)", report)
                exit(EXIT_FAILURE)
            }
        }
        print("Linux quick and deep scans passed.")
    }
}
