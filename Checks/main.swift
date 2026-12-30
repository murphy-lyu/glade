import Darwin
import Foundation

let fm = FileManager.default
let home = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent("cleanroom-fixture-\(UUID().uuidString)")
defer { try? fm.removeItem(at: home) }
let derived = home.appendingPathComponent("Library/Developer/Xcode/DerivedData")
let cache = home.appendingPathComponent(".gradle/caches")
let expected = [
    "Library/Developer/Xcode/DerivedData/Sample/Build/Intermediates.noindex/unit.o",
    "Library/Developer/Xcode/DerivedData/ModuleCache.noindex/Module.pcm",
    ".gradle/caches/build-cache-1/cache-entry",
    ".gradle/caches/build-cache-12/cache-entry"
]
let excluded = [
    "Library/Developer/Xcode/DerivedData/Other/build/Intermediates.noindex/custom.o",
    "Library/Developer/Xcode/DerivedData/Repo/Build/Intermediates.noindex/.git",
    ".gradle/caches/modules-2/dependency.jar",
    ".gradle/caches/build-cache-/cache-entry",
    ".gradle/caches/build-cache-12-old/cache-entry"
]
let sessions = [
    ".codex/sessions/2026/12/18/rollout-active.jsonl",
    ".codex/archived_sessions/rollout-archived.jsonl.zst",
    ".gemini/tmp/sample/chats/session-legacy.json",
    ".gemini/tmp/sample/chats/session-current.jsonl"
]
let unrelated = [
    ".codex/sessions/2026/12/18/other.jsonl",
    ".codex/sessions/unknown/rollout-fake.jsonl",
    ".codex/state.sqlite",
    ".gemini/tmp/sample/checkpoints/session-checkpoint.jsonl",
    ".gemini/tmp/sample/chats/nested/session-nested.json"
]
let paths = expected + excluded + sessions + unrelated + [".gradle/caches/CACHEDIR.TAG"]
let payload = Data(repeating: 7, count: 8192)
for path in paths {
    let file = home.appendingPathComponent(path)
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try payload.write(to: file)
}
try fm.createSymbolicLink(at: cache.appendingPathComponent("build-cache-2"),
                          withDestinationURL: derived)
let chat = home.appendingPathComponent(".gemini/tmp/sample/chats")
try fm.linkItem(at: home.appendingPathComponent(sessions[2]), to: chat.appendingPathComponent("session-hardlink.json"))
try fm.createSymbolicLink(at: chat.appendingPathComponent("session-link.jsonl"),
                          withDestinationURL: home.appendingPathComponent(unrelated[0]))
let result = try Scanner.run(home: home)
precondition(result.protectedSessions.map(\.files) == [1, 1, 2], "Unexpected protected session count")
precondition(result.protectedSessions.map(\.issues) == [0, 0, 1], "Session symlink should be skipped")
let allocated = try sessions.map { path in
    let values = try home.appendingPathComponent(path).resourceValues(forKeys: [.fileAllocatedSizeKey])
    return Int64(values.fileAllocatedSize ?? 0)
}
precondition(result.protectedSessions.map(\.bytes) == [allocated[0], allocated[1], allocated[2] + allocated[3]])

let found = Set(result.tools.flatMap(\.candidates).map { $0.url.pathComponents.suffix(3).joined(separator: "/") })
let wanted = Set(expected.map { home.appendingPathComponent($0).deletingLastPathComponent().pathComponents.suffix(3).joined(separator: "/") })
precondition(found == wanted, "Candidate selection mismatch: \(found)")
for path in paths {
    let after = try Data(contentsOf: home.appendingPathComponent(path))
    precondition(after == payload)
}
print("PASS: Xcode paths, Gradle paths, protected samples, symlink exclusion protected session measurements and unchanged file bytes")

try fm.removeItem(at: home.appendingPathComponent(expected[0]))
try fm.removeItem(at: home.appendingPathComponent(expected[2]))
try fm.removeItem(at: home.appendingPathComponent(sessions[0]))
let afterGradleCleanup = try Scanner.refreshAfterCleanup(result, scope: .gradle, home: home)
precondition(afterGradleCleanup.tools[0].bytes == result.tools[0].bytes)
precondition(afterGradleCleanup.tools[1].bytes < result.tools[1].bytes)
precondition(afterGradleCleanup.tools[1].candidates.count == 1)
precondition(afterGradleCleanup.protectedSessions.map(\.bytes) == result.protectedSessions.map(\.bytes))
let afterXcodeCleanup = try Scanner.refreshAfterCleanup(result, scope: .xcode, home: home)
precondition(afterXcodeCleanup.tools[0].candidates.count == 1)
precondition(afterXcodeCleanup.tools[1].candidates.count == 2)
let afterAndroidCleanup = try Scanner.refreshAfterCleanup(result, scope: .disk, home: home)
precondition(afterAndroidCleanup.tools.map(\.bytes) == result.tools.map(\.bytes))
print("PASS: post-cleanup refresh updates only the affected inventory")

let project = home.appendingPathComponent("project")
let generated = project.appendingPathComponent(".local/output")
try fm.createDirectory(at: generated, withIntermediateDirectories: true)
let largeFile = generated.appendingPathComponent("large.bin")
try Data(repeating: 3, count: 65_536).write(to: largeFile)
try Data(repeating: 2, count: 8_192).write(to: generated.appendingPathComponent("small.bin"))
try fm.linkItem(at: largeFile, to: project.appendingPathComponent("same-inode.bin"))
try fm.createSymbolicLink(at: generated.appendingPathComponent("outside"), withDestinationURL: derived)
let usage = try ProjectUsage.scan(project)
let local = usage.rows(in: 0).first(where: { $0.name == ".local" })?.folder
guard let local, let output = usage.rows(in: local).first?.folder else {
    fatalError("Project hierarchy missing")
}
precondition(usage.folders[output].parent == local)
precondition(usage.folders.reduce(0) { $0 + $1.fileCount } == 2, "Hard link should count once")
precondition(usage.skipped == 1 && !usage.reachedLimit)
var expectedBlocks: Int64 = 0
for url in [project, generated.deletingLastPathComponent(), generated, largeFile,
            generated.appendingPathComponent("small.bin")] {
    var info = stat()
    precondition(lstat(url.path, &info) == 0)
    expectedBlocks += Int64(info.st_blocks)
}
precondition(usage.folders[0].bytes == expectedBlocks * 512)
let rootRows = usage.rows(in: 0)
precondition(rootRows.map(\.bytes) == rootRows.map(\.bytes).sorted(by: >))
let limited = try ProjectUsage.scan(project, limit: 1)
precondition(limited.reachedLimit && limited.folders[0].bytes < usage.folders[0].bytes)
print("PASS: project hierarchy, hidden directories, sizing order, hard link deduplication, symlink exclusion and bounded scan")

let gradleProject = project.appendingPathComponent("gradle-project")
let script = gradleProject.appendingPathComponent("scripts/build-local.sh")
try fm.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data().write(to: gradleProject.appendingPathComponent("settings.gradle"))
let projectCache = gradleProject.appendingPathComponent(".gradle-user-home/caches")
let buildHome = home.appendingPathComponent("builder-home", isDirectory: true)
let globalModules = buildHome.appendingPathComponent(".gradle/caches/modules-2")
for directory in [projectCache, globalModules] {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("measure.bin")
    try payload.write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    try handle.synchronize()
    try handle.close()
}
let gradleScript = #"""
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export GRADLE_USER_HOME="${FIXTURE_GRADLE_HOME:-$PROJECT_DIR/.gradle-user-home}"
if [ -d "$HOME/.gradle/caches/modules-2" ]; then
  export GRADLE_RO_DEP_CACHE="$HOME/.gradle/caches"
fi
cd "$PROJECT_DIR"
"""#
let conventional = try GradleProjectUsage.inspect(ProjectUsage.scan(gradleProject), userHome: buildHome, environment: [:])
precondition(conventional == nil, "Directory name alone must not identify a Gradle Home")
try Data(gradleScript.utf8).write(to: script)
let gradleSnapshot = try ProjectUsage.scan(gradleProject)
let configured = try GradleProjectUsage.inspect(gradleSnapshot, userHome: buildHome, environment: [:])
precondition(configured?.projectCache.url.path == projectCache.path)
func allocatedSize(ofFixtureDirectory directory: URL) -> Int64 {
    [directory, directory.appendingPathComponent("measure.bin")].reduce(0) { total, url in
        var info = stat()
        precondition(lstat(url.path, &info) == 0)
        return total + Int64(info.st_blocks) * 512
    }
}
let expectedProjectCache = allocatedSize(ofFixtureDirectory: projectCache)
precondition(configured?.projectCache.bytes == expectedProjectCache,
             "Project cache: \(String(describing: configured?.projectCache.bytes)), expected \(expectedProjectCache)")
precondition(configured?.sharedDependencies?.url.path == globalModules.path)
let expectedGlobal = allocatedSize(ofFixtureDirectory: globalModules)
precondition(configured?.sharedDependencies?.bytes == expectedGlobal,
             "Shared cache: \(String(describing: configured?.sharedDependencies?.bytes)), expected \(expectedGlobal), \(String(describing: configured?.sharedDependencies?.note)); urls \(globalModules.standardizedFileURL.path), \(globalModules.resolvingSymlinksInPath().path)")
precondition(configured?.usesGlobalDependencyCache == true)
precondition(gradleSnapshot.folders.first?.children.contains(where: {
    gradleSnapshot.folders[$0].url.path == globalModules.path
}) == false, "External dependencies must not enter the project total")
let external = home.appendingPathComponent("override")
let overridden = try GradleProjectUsage.inspect(gradleSnapshot, userHome: buildHome,
                                                environment: ["FIXTURE_GRADLE_HOME": external.path])
precondition(overridden?.home.url.path == external.path && overridden?.home.bytes == nil)
precondition(overridden?.homeOverride == "FIXTURE_GRADLE_HOME")
try Data(gradleScript.replacingOccurrences(of: "$PROJECT_DIR/.gradle-user-home", with: "$PROJECT_DIR/../unowned").utf8)
    .write(to: script)
let escaping = try GradleProjectUsage.inspect(gradleSnapshot, userHome: buildHome, environment: [:])
precondition(escaping == nil, "Static path must remain inside the project")
print("PASS: project Gradle declaration, local cache, shared dependencies, override and unknown layout")

let spaceRoot = home.appendingPathComponent("different-name project")
let imageFolder = spaceRoot.appendingPathComponent("fixture-images/abi")
let avdFolder = spaceRoot.appendingPathComponent("devices/phone.avd")
let packagesFolder = spaceRoot.appendingPathComponent("frontend/node_modules")
let nestedTree = spaceRoot.appendingPathComponent("trials/alternate-checkout")
let releaseFolder = spaceRoot.appendingPathComponent("release-output")
for directory in [imageFolder, avdFolder, packagesFolder, nestedTree, releaseFolder] {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
}
try payload.write(to: imageFolder.appendingPathComponent("system.img"))
try Data("image.sysdir.1 = \(imageFolder.path)/\n".utf8).write(to: avdFolder.appendingPathComponent("config.ini"))
try payload.write(to: packagesFolder.appendingPathComponent("dependency.js"))
for name in ["package.json", "pnpm-lock.yaml"] {
    try payload.write(to: packagesFolder.deletingLastPathComponent().appendingPathComponent(name))
}
try Data("gitdir: /unused\n".utf8).write(to: nestedTree.appendingPathComponent(".git"))
try payload.write(to: releaseFolder.appendingPathComponent("sample.apk"))
try fm.createSymbolicLink(at: spaceRoot.appendingPathComponent("external-content"), withDestinationURL: project)
let firstSpace = ProjectSpaceReport(usage: try ProjectUsage.scan(spaceRoot), previous: nil,
                                    now: Date(timeIntervalSince1970: 10))
precondition(firstSpace.change == nil)
precondition(firstSpace.findings.contains { $0.path == "fixture-images/abi" && $0.advice == .keep && $0.reason.contains("1") })
precondition(firstSpace.findings.contains { $0.path == "devices/phone.avd" && $0.advice == .keep })
precondition(firstSpace.findings.contains { $0.path == "trials/alternate-checkout" && $0.advice == .keep })
precondition(firstSpace.findings.contains { $0.path == "frontend/node_modules" && $0.advice == .rebuildable })
precondition(firstSpace.findings.contains { $0.path == "release-output" && $0.advice == .review })
precondition(!firstSpace.findings.contains { $0.path.hasPrefix("external-content") })
try payload.write(to: packagesFolder.appendingPathComponent("added.js"))
let secondSpace = ProjectSpaceReport(usage: try ProjectUsage.scan(spaceRoot), previous: firstSpace.snapshot,
                                     now: Date(timeIntervalSince1970: 20))
precondition((secondSpace.change ?? 0) > 0 && secondSpace.growingFolders.first?.name == "frontend")
let partialSpace = ProjectSpaceReport(usage: try ProjectUsage.scan(spaceRoot, limit: 3),
                                      previous: secondSpace.snapshot, now: Date(timeIntervalSince1970: 30))
precondition(partialSpace.snapshot.partial && partialSpace.change == nil)
let replacement = home.appendingPathComponent("old-project")
try fm.moveItem(at: spaceRoot, to: replacement)
try fm.createDirectory(at: spaceRoot, withIntermediateDirectories: true)
let replacementSpace = ProjectSpaceReport(usage: try ProjectUsage.scan(spaceRoot), previous: secondSpace.snapshot,
                                          now: Date(timeIntervalSince1970: 40))
precondition(replacementSpace.change == nil)
print("PASS: project space policies, isolated growth, partial scans and replaced roots")
