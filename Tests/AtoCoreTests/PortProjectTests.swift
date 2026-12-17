import Darwin
import XCTest
@testable import AtoCore

final class PortProjectTests: XCTestCase {
    private func detect(_ name: String, path: String? = nil, _ files: Set<String> = []) -> PortStack? {
        PortStackDetector.detect(processName: name, executablePath: path, files: files)
    }

    // MARK: Stack mapping

    func testRuntimeNames() {
        XCTAssertEqual(detect("node"), .node)
        XCTAssertEqual(detect("node", path: "/opt/homebrew/bin/node"), .node)
        XCTAssertEqual(detect("bun"), .bun)
        XCTAssertEqual(detect("python3.12", path: "/opt/homebrew/bin/python3.12"), .python)
        XCTAssertEqual(detect("Python", path: "/Library/Frameworks/Python.framework/Versions/3.11/bin/Python"), .python)
        XCTAssertEqual(detect("postgres", path: "/opt/homebrew/opt/postgresql@16/bin/postgres"), .postgres)
        XCTAssertEqual(detect("redis-server"), .redis)
        XCTAssertNil(detect("ruby"))
        XCTAssertNil(detect("nginx"))
    }

    func testNodeFrameworkMarkersWin() {
        XCTAssertEqual(detect("node", ["vite.config.ts"]), .vite)
        XCTAssertEqual(detect("node", ["next.config.mjs"]), .nextjs)
        XCTAssertEqual(detect("bun", ["vite.config.js"]), .vite)
        // Next beats Vite when both are present.
        XCTAssertEqual(detect("node", ["vite.config.ts", "next.config.js"]), .nextjs)
    }

    func testBunLockfileMakesANodeProcessBun() {
        XCTAssertEqual(detect("node", ["bun.lockb"]), .bun)
        XCTAssertEqual(detect("node", ["bun.lock"]), .bun)
        XCTAssertEqual(detect("node", ["vite.config.ts", "bun.lockb"]), .vite)
    }

    func testNextServerProcessTitle() {
        XCTAssertEqual(detect("next-server (v14.2.3)"), .nextjs)
    }

    func testFolderMarkersNameUnknownBinaries() {
        XCTAssertEqual(detect("api", ["go.mod"]), .go)
        XCTAssertEqual(detect("server", ["Cargo.toml"]), .rust)
        XCTAssertEqual(detect("uvicorn", ["pyproject.toml"]), .python)
        XCTAssertNil(detect("api", ["README.md"]))
    }

    func testBuildPathsNameUnknownBinaries() {
        XCTAssertEqual(detect("main", path: "/var/folders/ab/T/go-build123/b001/exe/main"), .go)
        XCTAssertEqual(detect("app", path: "/Users/me/app/target/debug/app"), .rust)
        XCTAssertEqual(detect("app", path: "/Users/me/app/target/release/app"), .rust)
    }

    func testKnownNameBeatsFolderMarkers() {
        XCTAssertEqual(detect("redis-server", ["go.mod"]), .redis)
        XCTAssertEqual(detect("python3", ["Cargo.toml"]), .python)
    }

    func testEveryStackHasADisplayName() {
        XCTAssertEqual(PortStack.allCases.count, 9)
        XCTAssertTrue(PortStack.allCases.allSatisfy { !$0.displayName.isEmpty })
        XCTAssertEqual(PortStack.nextjs.displayName, "Next.js")
    }

    func testCandidateFileNamesCoverTheMarkers() {
        let names = Set(PortStackDetector.candidateFileNames)
        XCTAssertTrue(names.isSuperset(of: ["bun.lockb", "go.mod", "Cargo.toml", "pyproject.toml", "vite.config.ts", "next.config.js"]))
    }

    // MARK: Folder

    func testFolderFromCwd() {
        XCTAssertNil(PortProject.folder(fromCwd: "/"))
        XCTAssertNil(PortProject.folder(fromCwd: ""))
        XCTAssertEqual(PortProject.folder(fromCwd: "/Users/me/app"), "/Users/me/app")
    }

    func testProtectedLocationsSkipMarkerChecks() {
        let home = "/Users/me"
        for path in [
            "/Users/me/Desktop", "/Users/me/Desktop/app", "/Users/me/Documents/code/web",
            "/Users/me/Downloads/x", "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/app",
            "/Volumes", "/Volumes/External/app",
        ] {
            XCTAssertTrue(PortProject.isProtectedLocation(path, home: home), path)
        }
        for path in [
            "/Users/me/code/app", "/Users/me", "/Users/me/Documents2/app", "/Users/me/Library/Caches/x",
            "/Users/other/Desktop/app", "/Volumesx/app", "/tmp/app",
        ] {
            XCTAssertFalse(PortProject.isProtectedLocation(path, home: home), path)
        }
        XCTAssertTrue(PortProject.isProtectedLocation("/Users/me/Documents/a", home: "/Users/me/"))
    }

    func testReadsOwnCurrentDirectory() {
        let info = PortProject.read(pid: getpid())
        let expected = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path
        XCTAssertEqual(info.folder.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, expected)
        // The package root holds Package.swift, which is no marker, but go.mod etc. must be absent.
        XCTAssertFalse(info.files.contains("go.mod"))
    }

    func testUnreadableProcessHasNoFolder() {
        XCTAssertEqual(PortProject.read(pid: 0), .none)
        XCTAssertEqual(PortProject.read(pid: Int32.max), .none)
    }

    // MARK: Cache

    private final class Counter: @unchecked Sendable {
        var reads: [Int32] = []
    }

    func testCacheReadsOncePerProcessAndForgetsGoneOnes() {
        let counter = Counter()
        let cache = PortProjectCache { pid in
            counter.reads.append(pid)
            return PortProjectInfo(folder: "/work/\(pid)", files: ["go.mod"])
        }
        XCTAssertEqual(cache.info(pid: 5, startTime: 1).folder, "/work/5")
        XCTAssertEqual(cache.info(pid: 5, startTime: 1).folder, "/work/5")
        XCTAssertEqual(counter.reads, [5])
        // A recycled pid has another start time.
        _ = cache.info(pid: 5, startTime: 2)
        XCTAssertEqual(counter.reads, [5, 5])
        _ = cache.info(pid: 6, startTime: 1)
        cache.keep([(5, 2)])
        XCTAssertEqual(cache.count, 1)
        _ = cache.info(pid: 6, startTime: 1)
        XCTAssertEqual(counter.reads, [5, 5, 6, 6])
    }

    private func port(_ p: UInt16, pid: Int32, name: String = "node", app: String? = nil, helper: Bool = false) -> ListeningPort {
        ListeningPort(port: p, pid: pid, processName: name, startTime: 1, uid: 501,
                      executablePath: "/opt/homebrew/bin/\(name)", scope: .localhost,
                      appBundlePath: app, isAppHelper: helper)
    }

    func testAnnotateAddsFolderAndStackAndSkipsApps() {
        let cache = PortProjectCache { _ in PortProjectInfo(folder: "/work/web", files: ["vite.config.ts"]) }
        let rows = [
            port(5173, pid: 10),
            port(9000, pid: 11, app: "/Applications/X.app"),
            port(9001, pid: 12, helper: true),
        ]
        let out = ListeningPortMath.annotate(rows, cache: cache)
        XCTAssertEqual(out[0].projectFolder, "/work/web")
        XCTAssertEqual(out[0].stack, .vite)
        XCTAssertNil(out[1].projectFolder)
        XCTAssertNil(out[1].stack)
        XCTAssertNil(out[2].projectFolder)
        XCTAssertEqual(cache.count, 1)
    }

    func testAnnotateLeavesUnreadableFolderEmpty() {
        let cache = PortProjectCache { _ in .none }
        let out = ListeningPortMath.annotate([port(3000, pid: 10)], cache: cache)
        XCTAssertNil(out[0].projectFolder)
        XCTAssertEqual(out[0].stack, .node)
    }

    // MARK: Pinned ports

    func testToggledPinsLastAndUnpins() {
        XCTAssertEqual(PinnedPorts.toggled([], port: 3000), [3000])
        XCTAssertEqual(PinnedPorts.toggled([3000], port: 5432), [3000, 5432])
        XCTAssertEqual(PinnedPorts.toggled([3000, 5432], port: 3000), [5432])
    }

    func testMergePutsPinnedFirstInPinOrderThenTheRestByPort() {
        let scan = [port(8080, pid: 3), port(3000, pid: 1), port(5432, pid: 2, name: "postgres"), port(9229, pid: 4)]
        let merged = PinnedPorts.merge(scan: scan, pinned: [5432, 8080])
        XCTAssertEqual(merged.map(\.port), [5432, 8080, 3000, 9229])
        XCTAssertEqual(merged.map(\.isPinned), [true, true, false, false])
        XCTAssertTrue(merged.allSatisfy { $0.row != nil })
    }

    func testMergeShowsPinnedPortsNothingListensOn() {
        let merged = PinnedPorts.merge(scan: [port(3000, pid: 1)], pinned: [6379, 3000])
        XCTAssertEqual(merged.map(\.port), [6379, 3000])
        XCTAssertNil(merged[0].row)
        XCTAssertTrue(merged[0].isPinned)
        XCTAssertEqual(merged[0].id, "pin:6379")
        XCTAssertEqual(merged[1].row?.pid, 1)
    }

    func testMergeKeepsEveryListenerOfAPinnedPortAndIgnoresDuplicatePins() {
        let scan = [port(3000, pid: 9), port(3000, pid: 4)]
        let merged = PinnedPorts.merge(scan: scan, pinned: [3000, 3000])
        XCTAssertEqual(merged.compactMap { $0.row?.pid }, [4, 9])
        XCTAssertEqual(merged.count, 2)
    }

    func testMergeWithNothingPinnedSortsByPortThenPid() {
        let merged = PinnedPorts.merge(scan: [port(81, pid: 2), port(80, pid: 5), port(80, pid: 1)], pinned: [])
        XCTAssertEqual(merged.compactMap { $0.row?.id }, ["1:80", "5:80", "2:81"])
        XCTAssertTrue(merged.allSatisfy { !$0.isPinned })
    }

    func testMergeOfNothing() {
        XCTAssertTrue(PinnedPorts.merge(scan: [], pinned: []).isEmpty)
        XCTAssertEqual(PinnedPorts.merge(scan: [], pinned: [22]).map(\.id), ["pin:22"])
    }
}
