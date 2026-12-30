import Darwin
import Foundation

struct ProjectProducts: Sendable, Identifiable {
    let root: URL
    var id: String { root.path }
    var products: [SpecialtyArtifact] = []
    var devices: Int64 = 0
    var evidence: Int64 = 0
    var held = 0
    private struct UnverifiedRepository: Error { let root: URL }
    var failedRepositories = Set<URL>()
    var gitCheckFailed = false

    mutating func checkGit(_ check: () throws -> Bool) -> Bool {
        do { return try check() }
        catch {
            if let failure = error as? UnverifiedRepository { failedRepositories.insert(failure.root) }
            gitCheckFailed = true
            return false
        }
    }

    var incomplete = false
    var bytes: Int64 { products.reduce(0) { $0 + $1.bytes } }

    static let formats: Set<String> = ["dex", "javac", "classes", "compile_app_classes_jar", "runtime_app_classes_jar", "project_dex_archive", "merged_res"]
    static func moduleCacheRepo(_ url: URL) -> URL? {
        guard !SpecialtyKind.cacheNames.contains(url.lastPathComponent),
              let index = url.pathComponents.lastIndex(of: ".build"), index > 1,
              url.pathComponents.count > index + 1,
              regular(url.appendingPathComponent("modules.timestamp")) else { return nil }
        let root = URL(fileURLWithPath: NSString.path(withComponents: Array(url.pathComponents.prefix(index))), isDirectory: true)
        return ProjectRetirement.repository(for: url, root: root)
    }

    static func module(_ url: URL) -> URL {
        url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func regular(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && s.st_flags & UInt32(SF_DATALESS) == 0
    }

    // Never run a project's wrapper or build scripts. Require an actual module and
    // a Git index. Nested checkouts must pass their own ignore rules.
    static func repository(_ url: URL) -> URL? {
        let base = module(url)
        guard let actual = realpath(url.path, nil) else { return nil }
        defer { free(actual) }
        guard formats.contains(url.lastPathComponent),
              url.deletingLastPathComponent().lastPathComponent == "intermediates",
              url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "build",
              String(cString: actual) == url.path,
              ["build.gradle", "build.gradle.kts"].contains(where: { regular(base.appendingPathComponent($0)) })
        else { return nil }
        var dir = base
        var settings = false
        for _ in 0..<12 {
            settings = settings || ["settings.gradle", "settings.gradle.kts"].contains { regular(dir.appendingPathComponent($0)) }
            var s = stat()
            if lstat(dir.appendingPathComponent(".git").path, &s) == 0 {
                return settings && (s.st_mode & S_IFMT == S_IFDIR || s.st_mode & S_IFMT == S_IFREG) ? dir : nil
            }
            if errno != ENOENT || dir.path == "/" { break }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    static func ignored(_ urls: [URL], in repo: URL,
                        environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Bool {
        // Inspect the target repository and its own index, independent of the launcher.
        let local = environment.filter { !$0.key.hasPrefix("GIT_") }
        let args = ["--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false",
                    "-C", repo.path, "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--"]
        let paths = urls.map { String($0.path.dropFirst(repo.path.count + 1)) }
        do {
            return try SpecialtyInspection.checkedCommand("/usr/bin/git", args + paths, acceptsNoMatches: false, environment: local).isEmpty
        } catch { throw UnverifiedRepository(root: repo) }
    }

    static func handles(ignoringParent: String? = nil) throws -> [String] {
        let output = try SpecialtyInspection.checkedCommand("/usr/sbin/lsof",
            ["-nP","-l","-a","-u",String(geteuid()),"-Fpn"], acceptsNoMatches: false)
        var result = [String]()
        var own = false
        for row in output.split(separator: "\n") {
            if row.first == "p" { own = Int32(row.dropFirst()) == getpid() }
            else if row.hasPrefix("n/") {
                // The mover itself holds the parent descriptor during the final check.
                if !own || (!row.hasSuffix("/build/intermediates") && String(row.dropFirst()) != ignoringParent) { result.append(String(row.dropFirst())) }
            }
            else if !["n","f","c"].contains(row.first) { throw CleanupError(L("无法完成占用检查，请稍后重试。")) }
        }
        return result
    }

    static func busy(_ url: URL, paths: [String]) -> Bool {
        let base = module(url).appendingPathComponent("build", isDirectory: true).path
        return paths.contains { $0 == base || $0.hasPrefix(base + "/") }
    }

    static func scan(_ root: URL, storage: CleanupStorage, paths: [String]?, sdk: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk")) throws -> Self {
        var result = Self(root: root)
        var retirement = ProjectRetirement()
        let paths = paths?.filter { $0.hasPrefix(root.path + "/") }
        var remaining = 1_500_000
        var modules = [URL: [URL]]()
        var groups = [URL: [URL]]()
        var seen = Set<ino_t>()
        let fd = open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { result.incomplete = true; return result }
        var base = stat()
        guard fstat(fd, &base) == 0 else { close(fd); result.incomplete = true; return result }

        // Walk by descriptor, ignoring source trees, dependency stores and Git objects.
        // Protected data contributes only to the explanation, never to the batch.
        func visit(_ fd: Int32, _ dir: URL, depth: Int, device: Bool, proof: Bool) throws {
            if !device && !proof && dir.pathComponents.contains(".build"),
               let repo = moduleCacheRepo(dir) {
                modules[repo,default: []].append(dir)
                close(fd)
                return
            }
            guard let stream = fdopendir(fd) else { close(fd); result.incomplete = true; return }
            defer { closedir(stream) }
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let e = readdir(stream) else { if errno != 0 { result.incomplete = true }; return }
                remaining -= 1
                guard remaining > 0 else { result.incomplete = true; return }
                let n = Int(e.pointee.d_namlen)
                let name = withUnsafeBytes(of: e.pointee.d_name) { String(decoding: $0.prefix(n), as: UTF8.self) }
                if [".","..",".git","node_modules","src","Sources","vendor","Pods",".signing","caches","DerivedData"].contains(name) { continue }
                if WorkspaceDiscovery.packages.contains((name as NSString).pathExtension) && !name.hasSuffix(".avd") { continue }
                let folder = e.pointee.d_type == DT_DIR || e.pointee.d_type == DT_UNKNOWN
                let image = device || name.hasSuffix(".img") || name.hasSuffix(".qcow2")
                let package = proof || ["apk","aab","aar","mp4","mov","zip"].contains((name as NSString).pathExtension.lowercased())
                if !folder && !image && !package && !name.hasSuffix(".jar") { continue }
                var s = stat()
                guard fstatat(fd,name,&s,AT_SYMLINK_NOFOLLOW) == 0, s.st_dev == base.st_dev,
                      s.st_flags & UInt32(SF_DATALESS) == 0 else { result.incomplete = true; continue }
                if s.st_mode & S_IFMT == S_IFREG {
                    if s.st_nlink > 1 && !seen.insert(s.st_ino).inserted { continue }
                    if !image && s.st_nlink == 1 && s.st_size >= 1_000_000 &&
                        (package || name.hasPrefix("android-all-")) {
                        retirement.record(dir.appendingPathComponent(name, isDirectory: false), size: s.st_size)
                    }
                    if image { result.devices += s.st_blocks * 512 }
                    else if package { result.evidence += s.st_blocks * 512 }
                    continue
                }
                guard s.st_mode & S_IFMT == S_IFDIR else { continue }
                let child = dir.appendingPathComponent(name, isDirectory: true)
                if dir.lastPathComponent == "ndk" && dir.deletingLastPathComponent().lastPathComponent.hasSuffix("-sdk") {
                    retirement.toolchains.append(child)
                }
                if dir.lastPathComponent == "intermediates", dir.deletingLastPathComponent().lastPathComponent == "build" {
                    if !device && !proof && formats.contains(name) {
                        if let repo = repository(child) { groups[repo, default: []].append(child) }
                        else { result.held += 1 }
                    }
                    continue
                }
                guard depth < 30 else { result.incomplete = true; continue }
                let sub = openat(fd,name,O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard sub >= 0 else { result.incomplete = true; continue }
                try visit(sub,child,depth: depth+1,device: device || name.hasSuffix(".avd") || name == "ndk",
                          proof: proof || ["evidence","verification","delivery","releases","outputs","review","captures"].contains(name))
            }
        }
        try visit(fd,root,depth: 0,device: false,proof: false)
        if let paths, !result.incomplete {
            try retirement.verify(root,storage: storage,handles: paths,sdk: sdk,result: &result)
        }
        for (repo, urls) in modules {
            try Task.checkCancellation()
            guard let paths else { result.held += urls.count; continue }
            for start in stride(from: 0, to: urls.count, by: 64) {
                let chunk = Array(urls[start...].prefix(64))
                let ignoredAll = result.checkGit({ try ignored(chunk, in: repo) })
                for url in chunk {
                    try Task.checkCancellation()
                    guard ignoredAll || (!result.failedRepositories.contains(repo) && result.checkGit({ try ignored([url], in: repo) })),
                          !paths.contains(where: { $0 == url.path || $0.hasPrefix(url.path + "/") }),
                          let item = try? storage.specialtySnapshot(url, kind: .swiftModules) else {
                        result.held += 1
                        continue
                    }
                    result.products.append(item)
                }
            }
        }
        for (repo, candidates) in groups {
            // Bound Git arguments on multi-module repositories.
            for start in stride(from: 0, to: candidates.count, by: 64) {
                let urls = Array(candidates[start...].prefix(64))
                try Task.checkCancellation()
                guard let paths else { result.held += urls.count; continue }
                let allIgnored = result.checkGit { try ignored(urls, in: repo) }
                for url in urls {
                    try Task.checkCancellation()
                    guard allIgnored || (!result.failedRepositories.contains(repo) && result.checkGit({ try ignored([url], in: repo) })),
                          !busy(url, paths: paths),
                          let item = try? storage.specialtySnapshot(url, kind: .androidIntermediate) else {
                        result.held += 1
                        continue
                    }
                    result.products.append(item)
                }
            }
        }
        return result
    }
}
