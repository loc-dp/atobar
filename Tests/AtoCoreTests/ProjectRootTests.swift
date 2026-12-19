import XCTest
@testable import AtoCore

final class ProjectRootTests: XCTestCase {
    private let home = "/Users/me"

    private func root(_ folder: String, git: Set<String> = []) -> String? {
        ProjectRoot.root(of: folder, home: home) { path in
            git.contains { path == $0 + "/.git" }
        }
    }

    func testNearestGitWins() {
        let repo = home + "/Code/shop"
        XCTAssertEqual(root(repo + "/apps/api", git: [repo]), repo)
        XCTAssertEqual(root(repo, git: [repo]), repo)
        XCTAssertEqual(root(repo + "/vendor/lib/src", git: [repo, repo + "/vendor/lib"]), repo + "/vendor/lib")
    }

    func testNoGitIsTheFolderItself() {
        XCTAssertEqual(root(home + "/Code/notes"), home + "/Code/notes")
        XCTAssertEqual(root("/private/tmp/demo/"), "/private/tmp/demo")
    }

    func testHomeRepositoryIsIgnored() {
        XCTAssertEqual(root(home + "/Code/notes", git: [home]), home + "/Code/notes")
        XCTAssertNil(root(home, git: [home]))
        XCTAssertNil(root(home + "/"))
        XCTAssertNil(root("/"))
        XCTAssertNil(root(""))
    }

    func testProtectedFolderMakesNoFileChecks() {
        for folder in [home + "/Documents/shop/apps/api", home + "/Desktop/x", home + "/Downloads/y",
                       home + "/Library/Mobile Documents/z", "/Volumes/Work/shop"] {
            let found = ProjectRoot.root(of: folder, home: home) { path in
                XCTFail("checked \(path)")
                return true
            }
            XCTAssertEqual(found, folder)
        }
    }

    func testInstallPrefixesAreNotProjects() {
        XCTAssertNil(root("/opt/homebrew/var/postgresql@16", git: ["/opt/homebrew"]))
        XCTAssertNil(root("/usr/local/var/redis", git: ["/usr/local"]))
        XCTAssertNil(root("/private/var/folders/ab/T"))
        XCTAssertNil(root(home + "/Library/Application Support/Postgres/var-16"))
    }

    func testHiddenHomeFolderNeedsGit() {
        XCTAssertNil(root(home + "/.cache/x"))
        XCTAssertEqual(root(home + "/.paseo/worktrees/a/web", git: [home + "/.paseo/worktrees/a"]),
                       home + "/.paseo/worktrees/a")
    }

    func testSimilarNamesAreNotInside() {
        XCTAssertEqual(root("/Users/me2/app"), "/Users/me2/app")
        XCTAssertEqual(root("/optional/app"), "/optional/app")
    }
}
