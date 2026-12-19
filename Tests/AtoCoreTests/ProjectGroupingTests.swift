import XCTest
@testable import AtoCore

final class ProjectGroupingTests: XCTestCase {
    private let home = "/Users/me"
    private var shop: String { home + "/Code/shop" }

    private func process(
        _ pid: Int32, _ name: String = "node", group: Int32 = 100, folder: String?, args: [String] = [],
        path: String? = "/opt/homebrew/bin/node", helper: Bool = false, uid: UInt32 = 501, files: Set<String> = []
    ) -> ProjectCandidate {
        ProjectCandidate(pid: pid, pgid: group, startTime: UInt64(pid) * 10, uid: uid, name: name, arguments: args,
                         executablePath: path, isAppHelper: helper, folder: folder, files: files)
    }

    private func port(_ port: UInt16, _ pid: Int32, _ name: String = "node", container: DockerContainerRef? = nil) -> ListeningPort {
        ListeningPort(port: port, pid: pid, processName: name, startTime: UInt64(pid) * 10, uid: 501,
                      executablePath: nil, scope: .localhost, appBundlePath: nil, isAppHelper: false, container: container)
    }

    private func list(
        _ ports: [ListeningPort], _ candidates: [ProjectCandidate], _ containers: [DockerContainer] = [], git: Set<String> = []
    ) -> ProjectList {
        ProjectGrouping.list(ports: ports, candidates: candidates, containers: containers, home: home,
                             exists: { path in git.contains { path == $0 + "/.git" } }, ownUID: 501, ownPID: 9)
    }

    private func pids(_ list: ProjectList) -> Set<Int32> {
        Set(list.projects.flatMap(\.items).compactMap { item in
            if case .process(let pid, _, _, _) = item.kind { return pid }
            return nil
        })
    }

    func testMonorepoIsOneProject() {
        let result = list(
            [port(4000, 11), port(3000, 10)],
            [process(10, folder: shop + "/apps/web", files: ["next.config.js"]),
             process(11, group: 200, folder: shop + "/apps/api")],
            git: [shop]
        )
        XCTAssertEqual(result.projects.map(\.name), ["shop"])
        XCTAssertEqual(result.projects[0].items.map(\.name), ["web", "api"])
        XCTAssertEqual(result.projects[0].items.map(\.badge), ["Next.js", "Node"])
        XCTAssertEqual(result.projects[0].ports, [3000, 4000])
        XCTAssertEqual(result.projects[0].browserPort, 3000)
        XCTAssertEqual(result.other, [])
    }

    func testBackgroundProcessNeedsSameGroupAndRoot() {
        let result = list([port(3000, 10)], [
            process(10, folder: shop),
            process(12, folder: shop, args: ["node", "dist/worker.js"]),
            process(13, group: 300, folder: shop, args: ["node", "other-terminal.js"]),
            process(14, folder: home + "/Code/blog", args: ["node", "elsewhere.js"]),
            process(15, folder: nil),
        ])
        XCTAssertEqual(result.projects.count, 1)
        XCTAssertEqual(result.projects[0].items.map(\.name), ["node", "worker"])
        XCTAssertEqual(result.projects[0].backgroundCount, 1)
    }

    func testInteractiveToolsAreNeverMembers() {
        let tools = ["zsh", "-zsh", "bash", "tmux", "nvim", "vim", "claude", "codex", "gemini", "ssh"]
        for (offset, name) in tools.enumerated() {
            let pid = Int32(50 + offset)
            let result = list([port(3000, 10), port(9000, pid, name)], [
                process(10, group: 100, folder: shop),
                process(pid, name, group: 200, folder: shop, path: "/opt/homebrew/bin/" + name),
            ])
            XCTAssertEqual(pids(result), [10], name)
            // Its port is still shown, outside any project.
            XCTAssertEqual(result.other.map(\.port), [9000], name)
        }
    }

    func testAgentRunByNodeIsNotAMember() {
        let agents = [
            ["node", "/opt/homebrew/bin/codex"],
            ["node", "--max-old-space-size=4096", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"],
            ["claude --resume"],
        ]
        for args in agents {
            let result = list([port(3000, 10), port(9000, 20)],
                              [process(10, folder: shop), process(20, group: 200, folder: shop, args: args)])
            XCTAssertEqual(pids(result), [10], "\(args)")
        }
        // Claude Code's binary is named after its version.
        let native = process(20, "2.1.0", group: 200, folder: shop, args: [], path: home + "/.local/share/claude/versions/2.1.0")
        XCTAssertEqual(pids(list([port(3000, 10), port(9000, 20)], [process(10, folder: shop), native])), [10])
    }

    /// An agent's own group holds its MCP servers, also ones that listen.
    func testAgentsHelpersAreNotMembers() {
        let result = list([port(8931, 10)], [
            process(5, "claude", folder: shop, path: "/usr/local/bin/claude"),
            process(10, folder: shop),
            process(11, folder: shop, args: ["node", "mcp-server.js"]),
        ])
        XCTAssertEqual(pids(result), [])
        XCTAssertEqual(result.other.map(\.port), [8931])
    }

    func testEditorsHelpersAreNotMembers() {
        let result = list([port(3000, 10)], [
            process(5, "Code Helper", folder: nil, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", helper: true),
            process(10, folder: shop),
            process(11, "gopls", folder: shop, path: home + "/go/bin/gopls"),
        ])
        XCTAssertEqual(pids(result), [])
    }

    func testPromptsAreNotMembers() {
        for args in [["python3"], ["/opt/homebrew/bin/node"], ["psql", "shop"]] {
            let result = list([port(3000, 10), port(3001, 12)], [
                process(10, folder: shop), process(11, "x", folder: shop, args: args, path: nil),
                process(12, group: 200, folder: shop),
            ])
            XCTAssertEqual(pids(result), [12], "\(args)")
        }
    }

    func testPostgresWorkersAreNotListed() {
        let data = home + "/pg/data"
        let result = list([port(5432, 10, "postgres")], [10, 11, 12].map {
            process($0, "postgres", folder: data, path: "/opt/homebrew/opt/postgresql@16/bin/postgres")
        })
        XCTAssertEqual(pids(result), [10])
    }

    /// `npm run dev` starts `sh -c next dev`: the shell is not listed, the rest still is.
    func testShellInsideTheJobDoesNotHideTheJob() {
        let result = list([port(3000, 10)], [
            process(8, folder: shop, args: ["npm run dev"]),
            process(10, folder: shop),
            process(12, "sh", folder: shop, path: "/bin/sh"),
        ])
        XCTAssertEqual(pids(result), [8, 10])
        XCTAssertEqual(result.projects[0].items.map(\.name), ["node", "npm run dev"])
    }

    func testAppHelpersAndSystemToolsStayOut() {
        let result = list([port(3000, 10), port(5000, 20), port(6000, 21), port(7000, 22)], [
            process(10, folder: shop),
            process(20, group: 400, folder: shop, helper: true),
            process(21, "python3", folder: shop, path: "/usr/bin/python3"),
            process(22, folder: shop, uid: 0),
        ])
        XCTAssertEqual(pids(result), [10])
        XCTAssertEqual(result.other.map(\.port), [5000, 6000, 7000])
    }

    func testComposeContainersJoinTheirProject() {
        let db = DockerContainer(id: "db1", name: "shop-db", image: "postgres", ports: [
            DockerPortMapping(publicPort: 5432, ip: "0.0.0.0", type: "tcp"),
            DockerPortMapping(publicPort: 5432, ip: "::", type: "tcp"),
        ], runtime: .orbstack, composeFolder: shop + "/infra")
        let queue = DockerContainer(id: "q1", name: "shop-queue", image: "rabbit", ports: [], composeFolder: shop, composeService: "queue")
        let ref = DockerContainerRef(id: "db1", name: "shop-db", image: "postgres")
        let result = list([port(3000, 10), port(5432, 70, "OrbStack Helper", container: ref)],
                          [process(10, folder: shop)], [db, queue], git: [shop])
        XCTAssertEqual(result.projects.count, 1)
        let project = result.projects[0]
        XCTAssertEqual(project.items.map(\.id), ["pid:10:100", "container:db1", "container:q1"])
        XCTAssertEqual(project.ports, [3000, 5432])
        XCTAssertEqual([project.processCount, project.containerCount, project.backgroundCount], [1, 2, 1])
        XCTAssertEqual(project.items.map(\.name), ["node", "shop-db", "queue"])
        XCTAssertEqual(project.items[1].badge, "OrbStack")
        XCTAssertEqual(result.other, [])
    }

    func testContainerWithoutLabelIsOther() {
        let db = DockerContainer(id: "db1", name: "db", image: "postgres",
                                 ports: [DockerPortMapping(publicPort: 5432, ip: nil, type: "tcp")])
        let ref = DockerContainerRef(id: "db1", name: "db", image: "postgres")
        let result = list([port(5432, 70, "com.docker.backend", container: ref)], [], [db])
        XCTAssertEqual(result.projects, [])
        XCTAssertEqual(result.other.map(\.port), [5432])
    }

    func testTwoPortsOneProcessIsOneItem() {
        let result = list([port(3001, 10), port(3000, 10)], [process(10, folder: shop)])
        XCTAssertEqual(result.projects[0].items.count, 1)
        XCTAssertEqual(result.projects[0].items[0].ports, [3000, 3001])
    }

    /// The pid was reused between the port scan and the process read.
    func testReusedPidIsNotPlaced() {
        let other = ProjectCandidate(pid: 10, pgid: 100, startTime: 1, uid: 501, name: "node", folder: shop)
        let result = list([port(3000, 10)], [other])
        XCTAssertEqual(result.projects, [])
        XCTAssertEqual(result.other.map(\.port), [3000])
    }

    func testSameNamedProjectsShowTheirParent() {
        let result = list([port(3000, 10), port(3001, 11)],
                          [process(10, folder: home + "/a/web"), process(11, group: 200, folder: home + "/b/web")])
        XCTAssertEqual(result.projects.map(\.name), ["a/web", "b/web"])
    }

    func testUsageTotals() {
        var result = list([port(3000, 10)], [process(10, folder: shop), process(11, folder: shop)], [
            DockerContainer(id: "c", name: "c", image: "i", ports: [], composeFolder: shop),
        ])
        XCTAssertNil(result.projects[0].memoryBytes)
        XCTAssertNil(result.projects[0].cpuPercent)
        func rate(_ pid: Int32, _ cpu: Double, _ bytes: UInt64) -> ProcessRates {
            ProcessRates(pid: pid, cpuPercent: cpu, footprintBytes: bytes, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0)
        }
        result = result.applying(rates: [10: rate(10, 3, 100), 11: rate(11, 4, 20)], containerMemory: ["c": 5])
        XCTAssertEqual(result.projects[0].memoryBytes, 125)
        XCTAssertEqual(result.projects[0].cpuPercent, 7)
        // A container that did not answer is left out of the sum.
        result = result.applying(rates: [10: rate(10, 3, 100)], containerMemory: [:])
        XCTAssertEqual(result.projects[0].memoryBytes, 100)
        XCTAssertEqual(result.containerIDs, ["c"])
    }

    func testScriptNames() {
        func name(_ args: [String], _ process: String = "node") -> String? {
            ProjectToolPolicy.scriptName(name: process, executablePath: nil, arguments: args)
        }
        XCTAssertEqual(name(["node", "-r", "dotenv/config", "dist/worker.js"]), "worker")
        XCTAssertEqual(name(["node", "dist/index.js"]), nil)
        XCTAssertEqual(name(["node", "-e", "setInterval(()=>{})"]), nil)
        XCTAssertEqual(name(["bun", "run", "jobs.ts"], "bun"), "jobs")
        XCTAssertEqual(name(["/x/Python", "-m", "uvicorn", "api:app"], "Python"), "uvicorn")
        XCTAssertEqual(name(["python3.12", "seed.py"], "python3.12"), "seed")
        XCTAssertEqual(name(["npm run dev", "", ""]), "npm run dev")
        XCTAssertNil(name(["api", "worker"], "api"))
    }

    func testListRoundTripsThroughCodable() throws {
        let result = list([port(3000, 10), port(9000, 77, "x")], [process(10, folder: shop)])
        XCTAssertEqual(try JSONDecoder().decode(ProjectList.self, from: JSONEncoder().encode(result)), result)
    }
}
