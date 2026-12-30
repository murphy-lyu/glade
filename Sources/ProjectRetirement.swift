import Darwin
import Foundation

// Stored with the receipt. Restore never depends on the survivor still existing.
struct ProjectSurvivor: Codable, Equatable, Sendable {
    let url: URL
    let identity: CleanupIdentity
    let root: URL
}

struct ProjectRetirement {
    var copies = [Int64: [URL]]()
    var toolchains = [URL]()
    var limited = false
    private var count = 0

    mutating func record(_ url: URL, size: Int64) {
        guard size >= 1_000_000, ["apk","aar","zip","jar","mp4","mov"].contains(url.pathExtension.lowercased()) else { return }
        guard count < 4096 else { limited = true; return }
        count += 1
        copies[size, default: []].append(url)
    }

    static func kind(_ url: URL) -> SpecialtyKind? {
        let components = url.pathComponents
        guard components.contains(".local") || components.contains(".worktrees"),
              !components.contains(where: { [".git","src","libs","delivery","releases","release","backup","ndk"].contains($0)
                  || $0.hasSuffix(".avd") || $0.lowercased().contains("backup") }) else { return nil }
        let name = url.lastPathComponent.lowercased()
        if url.pathExtension.lowercased() == "jar" {
            return name.hasPrefix("android-all-") && (components.contains("robolectric-sdks") || components.contains("robolectric-maven")) ? .testDependency : nil
        }
        guard !["release","signed","production","backup"].contains(where: name.contains),
              components.contains(where: { ["outputs","review","evidence","verification","captures",".gradle"].contains($0) ||
                  $0.lowercased().contains("qa") || $0.lowercased().contains("acceptance") }) else { return nil }
        return .testCopy
    }

    static func repository(for url: URL, root: URL) -> URL? {
        guard url.path.hasPrefix(root.path + "/"), let actual = realpath(url.path, nil) else { return nil }
        defer { free(actual) }
        guard String(cString: actual) == url.path else { return nil }
        var dir = url.deletingLastPathComponent()
        while dir.path.count >= root.path.count {
            var s = stat()
            if lstat(dir.appendingPathComponent(".git").path, &s) == 0 {
                return s.st_mode & S_IFMT == S_IFREG || s.st_mode & S_IFMT == S_IFDIR ? dir : nil
            }
            guard errno == ENOENT, dir.path != "/" else { break }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    static func idle(_ url: URL, root: URL, handles: [String]) -> Bool {
        let parts = url.path.dropFirst(root.path.count + 1).split(separator: "/")
        guard let i = parts.firstIndex(where: { $0 == ".local" || $0 == ".worktrees" }), i + 2 < parts.count else { return false }
        let base = root.path + "/" + parts.prefix(i + 2).joined(separator: "/")
        return !handles.contains { $0 == base || $0.hasPrefix(base + "/") }
    }

    private static func configText(_ url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_mode & S_IFMT == S_IFREG,
              s.st_size >= 0, s.st_size <= 2_000_000, s.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let before = CleanupIdentity(s)
        var data = Data(count: Int(s.st_size))
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == data.count, fstat(fd,&s) == 0, CleanupIdentity(s) == before else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // Check direct references in ancestor build files and scripts. Do not
    // evaluate shell, Gradle or environment files supplied by a checkout.
    static func referenced(_ url: URL, root: URL, ndk: Bool) -> Bool {
        let token = ndk ? url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                        : url.lastPathComponent
        var dir = url.deletingLastPathComponent()
        var remaining = 1_000
        while dir.path.count >= root.path.count {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return true }
            var configs = files.map { dir.appendingPathComponent($0, isDirectory: false) }
            if files.contains("scripts") {
                let scripts = dir.appendingPathComponent("scripts")
                var st = stat()
                guard lstat(scripts.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                      let names = try? FileManager.default.contentsOfDirectory(atPath: scripts.path) else { return true }
                configs += names.map { scripts.appendingPathComponent($0, isDirectory: false) }
            }
            for config in configs where ["gradle","kts","sh","zsh","py","toml","cmake","mjs"].contains(config.pathExtension)
                || ["Makefile","local.properties","gradle.properties","CMakeLists.txt","package.json"].contains(config.lastPathComponent) {
                remaining -= 1
                guard remaining >= 0, !Task.isCancelled, let text = configText(config) else { return true }
                if text.contains(token) { return true }
            }
            if dir.path == root.path || dir.path == "/" { break }
            dir.deleteLastPathComponent()
        }
        return false
    }

    // Only consider private SDK copies beneath a build workspace. A system
    // installation is never a target. A matching version alone is insufficient.
    static func unreferenced(_ url: URL, repo: URL, workspace: URL? = nil) -> Bool {
        let sdk = url.deletingLastPathComponent().deletingLastPathComponent()
        guard sdk.deletingLastPathComponent().lastPathComponent == ".gradle",
              sdk.lastPathComponent.hasSuffix("-sdk"),
              url.deletingLastPathComponent().lastPathComponent == "ndk",
              url.lastPathComponent.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              FileManager.default.fileExists(atPath: url.appendingPathComponent("ndk-build").path),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("source.properties").path) else { return false }
        let env = ProcessInfo.processInfo.environment
        for key in ["ANDROID_HOME","ANDROID_SDK_ROOT","ANDROID_NDK_HOME","ANDROID_NDK_ROOT","NDK_HOME"] {
            if let path = env[key], path.contains(sdk.lastPathComponent) { return false }
        }
        // No project code is executed. Unknown, redirected or unreadable config blocks removal.
        var failed = false
        guard let entries = FileManager.default.enumerator(at: workspace ?? repo, includingPropertiesForKeys: [],
            errorHandler: { _,_ in failed = true; return false }) else { return false }
        var budget = 50_000
        for case let entry as URL in entries {
            budget -= 1
            if budget < 0 || Task.isCancelled { return false }
            if [".git","build","node_modules",".gradle","Pods","vendor"].contains(entry.lastPathComponent) {
                entries.skipDescendants()
                continue
            }
            guard ["gradle","kts","properties","sh","zsh","bash","py","js","mjs","yaml","yml","cmake","toml","xcconfig"].contains(entry.pathExtension)
                    || ["CMakeLists.txt","Makefile","Jenkinsfile","Fastfile"].contains(entry.lastPathComponent) else { continue }
            guard let text = configText(entry),
                  !text.contains(sdk.lastPathComponent), !text.contains("ndk.dir"), !text.contains("ndkPath"), !text.contains("ANDROID_NDK_HOME"), !text.contains("ANDROID_NDK_ROOT") else { return false }
        }
        return !failed
    }

    static func safe(_ item: SpecialtyArtifact, root: URL, handles: [String]) throws -> Bool {
        guard idle(item.url, root: root, handles: handles),
              !referenced(item.url,root: root,ndk: item.kind == .privateNDK),
              let repo = repository(for: item.url, root: root),
              try ProjectProducts.ignored([item.url], in: repo) else { return false }
        if item.kind == .privateNDK { return unreferenced(item.url, repo: repo, workspace: root) }
        return kind(item.url) == item.kind
    }

    static func valid(_ item: SpecialtyArtifact, storage: CleanupStorage, handles: () throws -> [String]) throws -> Bool {
        guard let keeper = item.survivor, keeper.url.path != item.url.path,
              !keeper.identity.sameObject(as: item.identity) else { return false }
        let copy = try storage.specialtySnapshot(keeper.url, kind: item.kind)
        guard copy.identity == keeper.identity && copy.fingerprint == item.fingerprint else { return false }
        return try safe(item, root: keeper.root, handles: handles())
    }

    func verify(_ root: URL, storage: CleanupStorage, handles: [String], sdk: URL,
                result: inout ProjectProducts) throws {
        if limited { result.incomplete = true }
        var budget: Int64 = 12_000_000_000
        for size in copies.keys.sorted(by: >) {
            guard let group = copies[size], group.count > 1 else { continue }
            var keep = [String: SpecialtyArtifact]()
            // Prefer a stable copy outside the temporary environment.
            let sorted = group.sorted {
                let a = Self.kind($0) == nil, b = Self.kind($1) == nil
                return a != b ? a : $0.path < $1.path
            }
            guard group.contains(where: { Self.kind($0) != nil }) else { continue }
            for url in sorted {
                try Task.checkCancellation()
                guard budget >= size else { result.incomplete = true; break }
                budget -= size
                let kind = Self.kind(url)
                guard var item = try? storage.specialtySnapshot(url, kind: kind ?? .testCopy) else { continue }
                if let keeper = keep[item.fingerprint] {
                    guard kind != nil, !keeper.identity.sameObject(as: item.identity),
                          Self.repository(for: url, root: root).map({ !result.failedRepositories.contains($0) }) == true,
                          result.checkGit({ try Self.safe(item, root: root, handles: handles) }) else { continue }
                    item.survivor = .init(url: keeper.url, identity: keeper.identity, root: root)
                    result.products.append(item)
                    if kind == .testCopy { result.evidence -= item.bytes }
                } else { keep[item.fingerprint] = item }
            }
        }
        for url in toolchains {
            try Task.checkCancellation()
            let keeper = sdk.appendingPathComponent("ndk").appendingPathComponent(url.lastPathComponent, isDirectory: true)
            guard Self.idle(url,root: root, handles: handles),
                  !Self.referenced(url,root: root,ndk: true),
                  let repo = Self.repository(for: url,root: root), Self.unreferenced(url,repo: repo,workspace: root),
                  result.checkGit({ try ProjectProducts.ignored([url],in: repo) }),
                  var item = try? storage.specialtySnapshot(url,kind: .privateNDK),
                  let copy = try? storage.specialtySnapshot(keeper,kind: .privateNDK),
                  copy.fingerprint == item.fingerprint, !item.identity.sameObject(as: copy.identity)
            else { result.held += 1; continue }
            item.survivor = .init(url: keeper, identity: copy.identity, root: root)
            result.devices = max(0,result.devices - item.bytes)
            result.products.append(item)
        }
    }
}
