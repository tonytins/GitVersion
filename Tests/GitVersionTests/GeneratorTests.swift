import Foundation
import Testing
@testable import GitVersionGeneratorCore

// MARK: - Fixtures

private let baseEnvironment: [String: String] = [
    "PATH": ProcessInfo.processInfo.environment["PATH", default: ""],
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1"
]

/// A throwaway Git repository that is removed when the fixture is released.
private final class TemporaryRepository {
    let root: URL
    private let git: GitCommand
    private var commitCount = 0

    init(initialize: Bool = true) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitVersionTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        git = try GitCommand(environment: baseEnvironment)
        if initialize {
            try run("init", "-q", "-b", "main")
            try run("config", "user.name", "Test")
            try run("config", "user.email", "test@example.invalid")
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func run(_ arguments: String...) throws -> String {
        try git.output(arguments, in: root)
    }

    func commit(_ message: String = "commit") throws {
        commitCount += 1
        // A counter keeps root commits with the same message from collapsing
        // into one object, which would make separate branches share history.
        try run("commit", "-q", "--allow-empty", "-m", "\(message) \(commitCount)")
    }

    func commitFile(_ path: String, contents: String = "x\n", message: String = "change") throws {
        try write(path, contents: contents)
        try run("add", "--", path)
        try commit(message)
    }

    func write(_ path: String, contents: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    func info(
        package: String? = nil,
        environment: [String: String] = [:]
    ) throws -> RepositoryInfo {
        let directory = package.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
        return try collectInfo(
            package: directory,
            environment: baseEnvironment.merging(environment) { _, new in new }
        )
    }
}

private func coreVersion(_ info: RepositoryInfo) -> String {
    let version = info.semanticVersion
    return "\(version.major).\(version.minor).\(version.patch)" + (version.label.map { "-\($0)" } ?? "")
}

// MARK: - Git commands

/// Blocks more concurrency-pool threads than the machine has cores, each
/// waiting on Git. Draining stderr on a Dispatch queue deadlocked here on macOS.
@Test func gitCommandsDoNotDeadlockWhenRunConcurrently() async throws {
    let git = try GitCommand(environment: baseEnvironment)
    let directory = FileManager.default.temporaryDirectory
    let count = ProcessInfo.processInfo.activeProcessorCount * 4

    let statuses = try await withThrowingTaskGroup(of: Int32.self) { group in
        for _ in 0..<count {
            group.addTask { try git.run(["--version"], in: directory).status }
        }
        return try await group.reduce(into: []) { $0.append($1) }
    }

    #expect(statuses.count == count)
    #expect(statuses.allSatisfy { $0 == 0 })
}

/// Walking up by `deletingLastPathComponent()` never reached a fixed point on
/// some Foundation versions, so a package outside a repository looped forever.
@Test func ancestorsEndAtTheRoot() {
    let paths = directoryAndAncestors(of: URL(fileURLWithPath: "/a/b/../c", isDirectory: true)).map(\.path)
    #expect(paths == ["/a/c", "/a", "/"])
    #expect(directoryAndAncestors(of: URL(fileURLWithPath: "/", isDirectory: true)).map(\.path) == ["/"])
}

#if os(macOS)
/// A swift.org toolchain sets `DEVELOPER_DIR` to its `.xctoolchain`, which
/// made Apple's `/usr/bin/git` shim fail with "missing xcrun".
@Test func ignoresDeveloperDirectoryWithoutXcrun() throws {
    let toolchain = FileManager.default.temporaryDirectory
        .appendingPathComponent("GitVersionTests-\(UUID().uuidString).xctoolchain", isDirectory: true)
    try FileManager.default.createDirectory(at: toolchain, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: toolchain) }

    let environment = baseEnvironment.merging(["DEVELOPER_DIR": toolchain.path]) { _, new in new }
    #expect(GitCommand.withoutUnusableDeveloperDirectory(environment)["DEVELOPER_DIR"] == nil)

    let git = try GitCommand(environment: environment)
    let result = try git.run(["--version"], in: FileManager.default.temporaryDirectory)
    #expect(result.status == 0, "\(result.errorOutput)")
}

@Test func keepsUsableDeveloperDirectory() throws {
    let developer = FileManager.default.temporaryDirectory
        .appendingPathComponent("GitVersionTests-\(UUID().uuidString)", isDirectory: true)
    let xcrun = developer.appendingPathComponent("usr/bin/xcrun")
    try FileManager.default.createDirectory(
        at: xcrun.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: developer) }
    try "#!/bin/sh\n".write(to: xcrun, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)

    let environment = ["DEVELOPER_DIR": developer.path]
    #expect(GitCommand.withoutUnusableDeveloperDirectory(environment)["DEVELOPER_DIR"] == developer.path)
}
#endif

// MARK: - Version parsing

@Test(arguments: [
    "1.2.3", "v1.2.3", "V1.2.3", "1.2", "v1.2", "0.0.0", "1.2.3-preview.1", "1.2-preview",
    "1.2.3-rc-1", "1.2.3-0a", "preview-1.2.3", "release-v1.2.3", "version-1.2.3", " 1.2.3\n"
])
func acceptsValidVersions(_ value: String) {
    #expect(SemanticVersion(parsing: value) != nil)
}

@Test(arguments: [
    "", "1", "1.2.3.4", "01.2.3", "1.2.3-", "1.2.3-a..b", "1.2.3-.a", "1.2.3-a.", "1.2.3-01",
    "1.2.3-é", "1.2.3+x", "x.y.z", "v2-beta", "v", "vv1.2.3", "release-1.2", "-1.2.3", "1..3", "1.2."
])
func rejectsInvalidVersions(_ value: String) {
    #expect(SemanticVersion(parsing: value) == nil)
}

@Test func parsesPartialVersionsAsPatchZero() throws {
    let version = try #require(SemanticVersion(parsing: "v1.2"))
    #expect(version.major == 1)
    #expect(version.minor == 2)
    #expect(version.patch == 0)
    #expect(version.label == nil)
}

@Test func parsesLeadingLabelAsPrereleaseLabel() throws {
    let version = try #require(SemanticVersion(parsing: "release-v2.0.0"))
    #expect(version.description == "2.0.0-release")
}

@Test func keepsAVersionLikeLabelPrefixIntact() throws {
    let version = try #require(SemanticVersion(parsing: "version-1.2.3"))
    #expect(version.label == "version")
    #expect(version.description == "1.2.3-version")
}

@Test(arguments: [
    ("1.2-3.4.5", "1.2.0-3.4.5"),
    ("1.2.3-preview-2.0.0", "1.2.3-preview-2.0.0")
])
func prefersTheStandardFormOverALeadingLabel(_ value: String, _ expected: String) throws {
    #expect(try #require(SemanticVersion(parsing: value)).description == expected)
}

@Test func buildMetadataIsOnlyAcceptedWhenAllowed() {
    #expect(SemanticVersion(parsing: "1.2.3+x.y", allowsBuildMetadata: true)?.buildMetadata == "x.y")
    #expect(SemanticVersion(parsing: "1.2+x", allowsBuildMetadata: true)?.description == "1.2.0+x")
    #expect(SemanticVersion(parsing: "release-1.2.3+x", allowsBuildMetadata: true)?.description == "1.2.3-release+x")
    #expect(SemanticVersion(parsing: "1.2.3+01", allowsBuildMetadata: true)?.buildMetadata == "01")
    #expect(SemanticVersion(parsing: "1.2.3+", allowsBuildMetadata: true) == nil)
    #expect(SemanticVersion(parsing: "1.2.3+a..b", allowsBuildMetadata: true) == nil)
}

@Test(arguments: [
    ("1.0.0", "2.0.0"), ("1.0.0", "1.1.0"), ("1.0.0", "1.0.1"), ("1.0.0-rc.1", "1.0.0"),
    ("1.0.0-alpha", "1.0.0-alpha.1"), ("1.0.0-alpha.1", "1.0.0-alpha.beta"),
    ("1.0.0-rc.2", "1.0.0-rc.10"), ("1.0.0-beta", "1.0.0-rc")
])
func comparesPrecedence(_ lower: String, _ higher: String) throws {
    let lowerVersion = try #require(SemanticVersion(parsing: lower))
    let higherVersion = try #require(SemanticVersion(parsing: higher))
    #expect(lowerVersion.hasLowerPrecedence(than: higherVersion))
    #expect(!higherVersion.hasLowerPrecedence(than: lowerVersion))
}

// MARK: - Remote URLs and branch names

@Test(arguments: [
    ("https://github.com/a/b.git", "https://github.com/a/b.git"),
    ("https://alice:secret@github.com/a/b.git", "https://github.com/a/b.git"),
    ("https://token@github.com/a/b.git", "https://github.com/a/b.git"),
    ("ssh://git@github.com/a/b.git", "ssh://github.com/a/b.git"),
    ("git@github.com:a/b.git", "git@github.com:a/b.git"),
    ("https://github.com/user@example/b.git", "https://github.com/user@example/b.git")
] as [(String, String)])
func keepsPublicRemotesWithoutCredentials(_ remote: String, _ expected: String) {
    #expect(publicRemoteURL(remote) == expected)
}

@Test(arguments: ["/srv/repo.git", "./repo", "../repo", "repo.git", "C:\\repo", "C:/repo", "file:///srv/repo.git"])
func hidesLocalRemotes(_ remote: String) {
    #expect(publicRemoteURL(remote) == nil)
}

@Test(arguments: [
    ("main", "main"), ("feature/Foo_Bar", "feature.foo.bar"), ("a--b", "a--b"), ("/x/", "x")
] as [(String, String)])
func normalizesBranchNames(_ branch: String, _ expected: String) {
    #expect(normalizedIdentifier(branch) == expected)
}

@Test func branchWithNoUsableCharactersHasNoIdentifier() {
    #expect(normalizedIdentifier("日本語") == nil)
}

@Test(arguments: [
    (["GITHUB_SHA": "abc", "GITHUB_HEAD_REF": "pr-branch", "GITHUB_REF_NAME": "42/merge"], "pr-branch"),
    (["GITHUB_SHA": "abc", "GITHUB_REF_TYPE": "branch", "GITHUB_REF_NAME": "main"], "main"),
    (["GITHUB_SHA": "abc", "GITHUB_REF_TYPE": "tag", "GITHUB_REF_NAME": "v1.0.0"], nil),
    (["GITHUB_SHA": "other", "GITHUB_HEAD_REF": "host-pr"], nil),
    (["CI_COMMIT_SHA": "abc", "CI_COMMIT_REF_NAME": "main"], "main"),
    (["CI_COMMIT_SHA": "abc", "CI_COMMIT_REF_NAME": "v1.0.0", "CI_COMMIT_TAG": "v1.0.0"], nil),
    (["BUILD_SOURCEVERSION": "abc", "BUILD_SOURCEBRANCH": "refs/heads/feature/x"], "feature/x"),
    (["BUILD_SOURCEVERSION": "abc", "BUILD_SOURCEBRANCH": "refs/tags/v1.0.0"], nil),
    (["GIT_COMMIT": "abc", "GIT_BRANCH": "origin/main"], "main"),
    ([:], nil)
] as [([String: String], String?)])
func readsContinuousIntegrationBranch(_ environment: [String: String], _ expected: String?) {
    #expect(continuousIntegrationBranch(in: environment, commit: "abc") == expected)
}

// MARK: - Closest reset

@Test func startsAtDefaultVersionWithNoResets() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.commit()
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "0.1.2")
}

@Test func incrementsFromVersionFile() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.2.3-preview.1\n")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.4-preview.1")
    #expect(info.commits == 1)
}

@Test func incrementsFromGitInfoFile() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitInfo.txt", contents: "2.1.0\n")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "2.1.1")
    #expect(info.commits == 1)
}

@Test func gitVersionFileBeatsGitInfoFileInSameDirectory() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "3.0.0\n")
    try repository.commitFile("GitInfo.txt", contents: "2.0.0\n")
    // The GitInfo.txt commit counts on top of GitVersion.txt's base.
    #expect(coreVersion(try repository.info()) == "3.0.1")
}

@Test func closerGitInfoFileBeatsGitVersionFileAbove() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.commitFile("app/GitInfo.txt", contents: "2.0.0\n")
    #expect(coreVersion(try repository.info(package: "app")) == "2.0.0")
}

@Test func invalidGitInfoFileFails() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitInfo.txt", contents: "not a version\n")
    #expect(throws: GeneratorError.self) { try repository.info() }
}

@Test func versionFileAcceptsPartialVersions() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.2\n")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "1.2.1")
}

@Test func versionFileAcceptsLeadingLabels() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "preview-1.2.3\n")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "1.2.4-preview")
}

@Test func tagOnHeadBeatsOlderVersionFile() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "0.1.0\n")
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    let info = try repository.info()
    #expect(coreVersion(info) == "5.0.0")
    #expect(info.tag == "v5.0.0")
}

@Test func versionDoesNotFallBackAfterTag() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "0.1.0\n")
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "5.0.1")
    #expect(info.tag == nil)
    #expect(info.baseTag == "v5.0.0")
}

@Test func versionFileDoesNotOverrideAnOlderTag() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "5.0.2")
    #expect(info.baseTag == "v5.0.0")
}

@Test func tagWinsOverVersionFileOnSameCommit() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.run("tag", "v2.0.0")
    #expect(coreVersion(try repository.info()) == "2.0.0")
}

@Test func annotatedTagsAreResets() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "-a", "v3.0.0", "-m", "release")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "3.0.1")
}

@Test func releaseTagBeatsPrereleaseTagOnSameCommit() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v1.0.0-rc.1")
    try repository.run("tag", "v1.0.0")
    #expect(coreVersion(try repository.info()) == "1.0.0")
}

@Test(arguments: ["v2-beta", "release"])
func skipsUnparseableTags(_ tag: String) throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v1.0.0")
    try repository.commit()
    try repository.run("tag", tag)
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "1.0.2")
    #expect(info.baseTag == "v1.0.0")
}

@Test func twoPartTagIsAReset() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v1.2")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.1")
    #expect(info.baseTag == "v1.2")
}

@Test func leadingLabelTagBecomesAPrerelease() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "preview-2.0.0")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "2.0.1-preview")
}

@Test func pathPrefixedTagUsesItsLastSegment() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "release/v1.2.3")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.4")
    #expect(info.baseTag == "release/v1.2.3")
}

@Test func pathPrefixedTagOnHeadIsReported() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "release/2.0.0")
    let info = try repository.info()
    #expect(coreVersion(info) == "2.0.0")
    #expect(info.tag == "release/2.0.0")
    #expect(info.baseTag == "release/2.0.0")
}

@Test func tagWithBuildMetadataIsAReset() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v1.2.3+x")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "1.2.4")
}

@Test func unrelatedTagOnHeadIsStillReported() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "nightly")
    let info = try repository.info()
    #expect(info.tag == "nightly")
    #expect(info.baseTag == nil)
}

@Test func tagOnlyReachableThroughMergeIsNotAReset() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.run("checkout", "-q", "-b", "side")
    try repository.commit()
    try repository.run("tag", "v9.0.0")
    try repository.run("checkout", "-q", "main")
    try repository.run("merge", "-q", "--no-ff", "-m", "merge", "side")
    #expect(coreVersion(try repository.info()) == "1.0.1")
}

// MARK: - Version branches

@Test func branchVersionWinsOverTagAndVersionFile() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "9.9.9\n")
    try repository.run("tag", "v8.8.8")
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.4")
    #expect(info.baseTag == nil)
}

@Test(arguments: [
    ("feature/1.2.3", "1.2.4"),
    ("release/1.2", "1.2.1"),
    ("preview-2.0.0", "2.0.1-preview")
])
func branchNameEncodesBaseVersion(_ branch: String, _ expected: String) throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", branch)
    try repository.commit()
    #expect(coreVersion(try repository.info()) == expected)
}

@Test func branchCountsOnlyCommitsSinceTheForkPoint() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", "release/1.0.0")
    try repository.run("checkout", "-q", "main")
    try repository.commit()
    try repository.commit()
    try repository.run("checkout", "-q", "release/1.0.0")
    try repository.commit()
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "1.0.2")
}

@Test func danglingOriginHeadFallsBackToLocalDefaultBranch() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    try repository.run("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/gone")
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.4")
    #expect(info.warning == nil)
}

@Test func ignoreBranchVersionFallsBackToTag() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v0.1.0")
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    let info = try repository.info(environment: ["GITVERSION_IGNORE_BRANCH_VERSION": "true"])
    #expect(coreVersion(info) == "0.1.1")
    #expect(info.baseTag == "v0.1.0")
}

@Test func ignoreBranchVersionRequiresATruthyValue() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    #expect(coreVersion(try repository.info(environment: ["GITVERSION_IGNORE_BRANCH_VERSION": "0"])) == "1.2.4")
    #expect(coreVersion(try repository.info(environment: ["GITVERSION_IGNORE_BRANCH_VERSION": "no"])) == "1.2.4")
}

@Test func ignoreTagVersionCountsFromTheVersionFile() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.commit()
    let info = try repository.info(environment: [ignoreTagVersionVariable: "true"])
    #expect(coreVersion(info) == "6.0.1")
    #expect(info.baseTag == nil)
}

@Test func ignoreTagVersionStillReportsTheTagOnHead() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.run("tag", "v5.0.0")
    let info = try repository.info(environment: [ignoreTagVersionVariable: "1"])
    #expect(coreVersion(info) == "6.0.0")
    #expect(info.tag == "v5.0.0")
}

@Test func ignoreTagVersionRequiresATruthyValue() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    #expect(coreVersion(try repository.info(environment: [ignoreTagVersionVariable: "no"])) == "5.0.1")
}

@Test func ignoreTagVersionWithNoVersionFileUsesTheDefault() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commit()
    #expect(coreVersion(try repository.info(environment: [ignoreTagVersionVariable: "yes"])) == "0.1.1")
}

@Test func settingsFileSetsSwitchesForEveryBuild() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.commitFile(settingsFileName, contents: "# Releases are tagged; the file names the version.\n\nGITVERSION_IGNORE_TAG_VERSION = true\nGITVERSION_ABBREV=8\n")
    let info = try repository.info()
    #expect(coreVersion(info) == "6.0.1")
    #expect(info.commit?.count == 8)
}

@Test func environmentWinsOverTheSettingsFile() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.commitFile(settingsFileName, contents: "GITVERSION_IGNORE_TAG_VERSION=true\n")
    #expect(coreVersion(try repository.info(environment: [ignoreTagVersionVariable: "false"])) == "5.0.2")
}

@Test func closestSettingsFileToPackageWins() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\n")
    try repository.commitFile(settingsFileName, contents: "GITVERSION_IGNORE_TAG_VERSION=true\n")
    try repository.commitFile("app/\(settingsFileName)", contents: "GITVERSION_ABBREV=6\n")
    let info = try repository.info(package: "app")
    // The closer file doesn't ignore tags, so the tag counts the three commits after it.
    #expect(coreVersion(info) == "5.0.3")
    #expect(info.commit?.count == 6)
}

@Test func settingsFileReadsWindowsLineEndings() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v5.0.0")
    try repository.commitFile("GitVersion.txt", contents: "6.0.0\r\n")
    try repository.commitFile(settingsFileName, contents: "GITVERSION_IGNORE_TAG_VERSION=on\r\n")
    #expect(coreVersion(try repository.info()) == "6.0.1")
}

@Test(arguments: [
    "GITVERSION_VERSION=1.0.0\n",
    "GITVERSION_IGNORE_TAGS=true\n",
    "GITVERSION_IGNORE_TAG_VERSION\n",
    "GITVERSION_ABBREV=8\nGITVERSION_ABBREV=9\n",
    "GITVERSION_ABBREV=3\n"
])
func invalidSettingsFileFails(_ contents: String) throws {
    let repository = try TemporaryRepository()
    try repository.commitFile(settingsFileName, contents: contents)
    #expect(throws: GeneratorError.self) {
        try repository.info()
    }
}

@Test func missingForkPointWarnsAndFallsBackToTag() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v0.1.0")
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    try repository.run("branch", "-D", "main")
    let info = try repository.info()
    #expect(coreVersion(info) == "0.1.1")
    #expect(info.warning != nil)
    #expect(info.baseTag == "v0.1.0")
}

@Test func unrelatedBranchHistoryWarnsAndUsesDefaultVersion() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "--orphan", "release/1.2.3")
    try repository.commit()
    let info = try repository.info()
    #expect(coreVersion(info) == "0.1.0")
    #expect(info.warning != nil)
}

@Test func continuousIntegrationBranchCanEncodeTheBaseVersion() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.commit()
    try repository.run("checkout", "-q", "--detach")
    let head = try repository.run("rev-parse", "HEAD")
    let info = try repository.info(environment: ["GIT_COMMIT": head, "GIT_BRANCH": "release/1.2.3"])
    #expect(coreVersion(info) == "1.2.4")
}

@Test func exactTagIsReportedWhenABranchProvidesTheBaseVersion() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", "release/1.2.3")
    try repository.run("tag", "nightly")
    let info = try repository.info()
    #expect(coreVersion(info) == "1.2.3")
    #expect(info.tag == "nightly")
    #expect(info.baseTag == nil)
}

// MARK: - First-parent counting

@Test func countsMergeButNotSideCommits() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.run("checkout", "-q", "-b", "side")
    try repository.commit()
    try repository.commit()
    try repository.commit()
    try repository.run("checkout", "-q", "main")
    try repository.run("merge", "-q", "--no-ff", "-m", "merge", "side")
    #expect(coreVersion(try repository.info()) == "1.0.1")
}

@Test func versionFileChangedOnSideBranchResetsAtMerge() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.run("checkout", "-q", "-b", "side")
    try repository.commitFile("GitVersion.txt", contents: "2.0.0\n")
    try repository.commit()
    try repository.run("checkout", "-q", "main")
    try repository.commit()
    try repository.run("merge", "-q", "--no-ff", "-m", "merge", "side")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "2.0.1")
}

@Test func uncommittedVersionFileTakesEffectAtHead() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.commit()
    try repository.write("GitVersion.txt", contents: "3.0.0\n")
    let info = try repository.info()
    #expect(coreVersion(info) == "3.0.0")
    #expect(info.isDirty)
}

// MARK: - Nested packages

@Test func findsNestedVersionFileAndCountsItsDirectory() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("packages/app/GitVersion.txt", contents: "9.0.0\n")
    try repository.commit()
    try repository.commitFile("packages/other/file.txt")
    try repository.commitFile("packages/app/Sources/file.txt")
    #expect(coreVersion(try repository.info(package: "packages/app")) == "9.0.1")
}

@Test func searchesUpwardForVersionFile() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("packages/GitVersion.txt", contents: "4.0.0\n")
    try repository.commitFile("packages/app/file.txt")
    try repository.commitFile("elsewhere/file.txt")
    #expect(coreVersion(try repository.info(package: "packages/app")) == "4.0.1")
}

@Test func closestVersionFileToPackageWins() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    try repository.commitFile("app/GitVersion.txt", contents: "2.0.0\n")
    #expect(coreVersion(try repository.info(package: "app")) == "2.0.0")
}

@Test func packagesBesideVersionFileDirectoryDoNotUseIt() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("app/GitVersion.txt", contents: "2.0.0\n")
    try repository.commitFile("other/file.txt")
    let info = try repository.info(package: "other")
    #expect(coreVersion(info) == "0.1.0")
    #expect(info.commits == 0)
}

@Test func defaultVersionStartsAtTheFirstCommitTouchingThePackage() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("README.md")
    try repository.commitFile("packages/app/file.txt")
    try repository.commitFile("packages/app/Sources/file.txt")
    try repository.commitFile("elsewhere/file.txt")
    let info = try repository.info(package: "packages/app")
    #expect(coreVersion(info) == "0.1.1")
    #expect(info.commits == 1)
}

@Test func packageWithoutHistoryStartsAtZero() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("README.md")
    try repository.write("empty/.keep", contents: "x\n")
    let info = try repository.info(package: "empty")
    #expect(coreVersion(info) == "0.1.0")
    #expect(info.commits == 0)
}

@Test func tagResetCountsOnlyCommitsInThePackage() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("README.md")
    try repository.run("tag", "v2.0.0")
    try repository.commitFile("packages/app/file.txt")
    try repository.commitFile("elsewhere/file.txt")
    let info = try repository.info(package: "packages/app")
    #expect(coreVersion(info) == "2.0.1")
    #expect(info.commits == 1)
    #expect(info.baseTag == "v2.0.0")
}

@Test func branchVersionCountsOnlyCommitsInThePackage() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("README.md")
    try repository.run("checkout", "-q", "-b", "release/1.5.0")
    try repository.commitFile("packages/app/file.txt")
    try repository.commitFile("elsewhere/file.txt")
    let info = try repository.info(package: "packages/app")
    #expect(coreVersion(info) == "1.5.1")
    #expect(info.commits == 1)
    #expect(info.warning == nil)
}

// MARK: - Repository state

@Test func dirtyStateDoesNotChangeTheVersion() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    let clean = try repository.info()
    try repository.write("untracked.txt", contents: "x\n")
    let dirty = try repository.info()
    #expect(!clean.isDirty)
    #expect(dirty.isDirty)
    #expect(clean.semanticVersion == dirty.semanticVersion)
    #expect(dirty.semanticVersion.buildMetadata?.contains("dirty") == false)
}

@Test func abbreviationSetsTheShortCommitLength() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    #expect(try repository.info().commit?.count == defaultAbbreviation)
    for (value, expected) in [("8", 8), (" 40\n", 40), ("4", 4)] {
        let info = try repository.info(environment: [abbreviationVariable: value])
        #expect(info.commit?.count == expected)
        #expect(info.fullCommit?.hasPrefix(try #require(info.commit)) == true)
    }
}

@Test(arguments: ["", " ", "3", "41", "0", "abc", "12.5", "-12", "+12", "1e2"])
func invalidAbbreviationFails(_ value: String) throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    #expect(throws: GeneratorError.self) {
        try repository.info(environment: [abbreviationVariable: value])
    }
}

@Test func untrackedFilesAreDirtyWhateverTheStatusConfiguration() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("config", "status.showUntrackedFiles", "no")
    try repository.write("untracked.txt", contents: "x\n")
    #expect(try repository.info().isDirty)
}

@Test func detachedCheckoutHasNoBranchAndOneCommitIdentifier() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "--detach")
    let info = try repository.info()
    #expect(info.branch == nil)
    #expect(info.semanticVersion.buildMetadata == info.commit)
    #expect(info.fullCommit?.count == 40)
    #expect(info.fullCommit?.hasPrefix(try #require(info.commit)) == true)
}

@Test func detachedCheckoutUsesMatchingContinuousIntegrationBranch() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "--detach")
    let head = try repository.run("rev-parse", "HEAD")
    let matching = try repository.info(environment: ["GIT_COMMIT": head, "GIT_BRANCH": "origin/main"])
    #expect(matching.branch == "main")
    let other = try repository.info(environment: ["GIT_COMMIT": "0000", "GIT_BRANCH": "origin/main"])
    #expect(other.branch == nil)
}

@Test func branchAndTagWithSameNameDoNotBreakCollection() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("tag", "v1.0.0")
    try repository.commit()
    try repository.run("branch", "v1.0.0")
    try repository.commit()
    #expect(coreVersion(try repository.info()) == "1.0.2")
}

@Test func gitTraceDoesNotAffectMetadata() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    let info = try repository.info(environment: ["GIT_TRACE": "1"])
    #expect(info.commit?.count == defaultAbbreviation)
    #expect(!info.isDirty)
}

@Test func repositoryVariablesFromGitHooksAreIgnored() throws {
    let repository = try TemporaryRepository()
    let other = try TemporaryRepository()
    try repository.commit("this repository")
    try other.commit("another repository")
    let expected = try repository.run("rev-parse", "HEAD")
    let info = try repository.info(environment: ["GIT_DIR": other.root.appendingPathComponent(".git").path])
    #expect(info.fullCommit == expected)
}

@Test func removesCredentialsFromRepositoryURL() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("remote", "add", "origin", "https://alice:secret@github.com/a/b.git")
    #expect(try repository.info().repositoryURL == "https://github.com/a/b.git")
}

// MARK: - Failures

@Test func shallowCloneFails() throws {
    let source = try TemporaryRepository()
    try source.commit()
    try source.commit()
    let clone = try TemporaryRepository(initialize: false)
    try clone.run("clone", "-q", "--depth", "1", "file://\(source.root.path)", ".")
    #expect(throws: GeneratorError.self) { try clone.info() }
}

@Test func repositoryWithNoCommitsFails() throws {
    let repository = try TemporaryRepository()
    #expect(throws: GeneratorError.self) { try repository.info() }
}

@Test func corruptRepositoryFailsInsteadOfReportingUnknown() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try FileManager.default.removeItem(at: repository.root.appendingPathComponent(".git/HEAD"))
    #expect(throws: GeneratorError.self) { try repository.info() }
}

@Test(arguments: ["", "not a version\n", "1.2.3-\n"])
func invalidVersionFileFails(_ contents: String) throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: contents)
    #expect(throws: GeneratorError.self) { try repository.info() }
}

// MARK: - Builds without a repository

@Test func noRepositoryReportsUnknownWithWarning() throws {
    let directory = try TemporaryRepository(initialize: false)
    let info = try directory.info()
    #expect(info.semanticVersion.description == "0.0.0+unknown")
    #expect(info.commit == nil)
    #expect(info.branch == nil)
    #expect(info.warning != nil)
}

@Test func noRepositoryUsesVersionFileAsUnknownBaseline() throws {
    let directory = try TemporaryRepository(initialize: false)
    try directory.write("GitVersion.txt", contents: "1.2.0\n")
    #expect(try directory.info().semanticVersion.description == "1.2.0+unknown")
}

@Test func noRepositoryUsesGitInfoFileAsUnknownBaseline() throws {
    let directory = try TemporaryRepository(initialize: false)
    try directory.write("GitInfo.txt", contents: "1.3.0\n")
    #expect(try directory.info().semanticVersion.description == "1.3.0+unknown")
}

@Test func noRepositoryDoesNotNeedGit() throws {
    let directory = try TemporaryRepository(initialize: false)
    let info = try collectInfo(package: directory.root, environment: ["PATH": ""])
    #expect(info.semanticVersion.description == "0.0.0+unknown")
}

@Test func repositoryWithoutGitInstalledFails() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    #expect(throws: GeneratorError.self) {
        try collectInfo(package: repository.root, environment: ["PATH": ""])
    }
}

@Test func overrideReplacesEverything() throws {
    let repository = try TemporaryRepository()
    try repository.commitFile("GitVersion.txt", contents: "1.0.0\n")
    let info = try repository.info(environment: ["GITVERSION_VERSION": "1.2.7+fedora.1"])
    #expect(info.semanticVersion.description == "1.2.7+fedora.1")
    #expect(info.baseVersion.description == "1.2.7")
    #expect(info.commit == nil)
    #expect(info.warning == nil)
}

@Test func overrideAcceptsPartialVersions() throws {
    let directory = try TemporaryRepository(initialize: false)
    #expect(try directory.info(environment: ["GITVERSION_VERSION": "2.1"]).semanticVersion.description == "2.1.0")
}

@Test func overrideWorksInShallowClone() throws {
    let source = try TemporaryRepository()
    try source.commit()
    try source.commit()
    let clone = try TemporaryRepository(initialize: false)
    try clone.run("clone", "-q", "--depth", "1", "file://\(source.root.path)", ".")
    #expect(try clone.info(environment: ["GITVERSION_VERSION": "1.2.7"]).semanticVersion.description == "1.2.7")
}

@Test func invalidOverrideFails() throws {
    let directory = try TemporaryRepository(initialize: false)
    #expect(throws: GeneratorError.self) {
        try directory.info(environment: ["GITVERSION_VERSION": "banana"])
    }
}

@Test func emptyOverrideIsIgnored() throws {
    let directory = try TemporaryRepository(initialize: false)
    #expect(try directory.info(environment: ["GITVERSION_VERSION": ""]).semanticVersion.description == "0.0.0+unknown")
}

// MARK: - Generated source

@Test func generatedSourceEscapesValuesAndHasNoPublicAPI() throws {
    let repository = try TemporaryRepository()
    try repository.commit()
    try repository.run("checkout", "-q", "-b", #"we"ird$(x)"#)
    try repository.run("remote", "add", "origin", #"https://x/"); fatalError("pwn"#)
    let source = generatedSource(for: try repository.info())
    #expect(source.contains(#"Optional("we\"ird$(x)")"#))
    #expect(source.contains(#"Optional("https://x/\"); fatalError(\"pwn")"#))
    #expect(!source.contains("public"))
}
