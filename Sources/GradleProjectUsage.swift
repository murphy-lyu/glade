import Darwin
import Foundation

struct ProjectInspection: Sendable {
    let usage: ProjectUsage
    let gradle: GradleProjectUsage?

    static func scan(_ root: URL) throws -> ProjectInspection {
        let usage = try ProjectUsage.scan(root)
        let gradle = try GradleProjectUsage.inspect(usage)
        return ProjectInspection(usage: usage, gradle: gradle)
    }
}

struct GradleProjectUsage: Encodable, Sendable {
    struct Location: Encodable, Sendable {
        let url: URL
        let bytes: Int64?
        let note: String?
    }

    let source: URL
    let homeOverride: String?
    let home: Location
    let projectCache: Location
    let sharedDependencies: Location?
    let usesGlobalDependencyCache: Bool

    static func inspect(_ project: ProjectUsage,
                        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                        environment: [String: String] = ProcessInfo.processInfo.environment) throws -> GradleProjectUsage? {
        try Task.checkCancellation()
        let root = project.folders[0].url
        let source = root.appendingPathComponent("scripts/build-local.sh")
        guard ["settings.gradle", "settings.gradle.kts"].contains(where: {
            var info = stat()
            return lstat(root.appendingPathComponent($0).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }), let script = readScript(source) else { return nil }

        // Recognize a fixed project-relative declaration, optionally with a shell environment override.
        // Do not source the script or guess from a directory name.
        let lines = script.components(separatedBy: .newlines)
        let declarations = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("export GRADLE_USER_HOME=") }
        guard lines.contains(#"PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)""#),
              lines.contains(#"cd "$PROJECT_DIR""#),
              declarations.count == 1, let declaration = declarations.first,
              let match = homeDeclaration.firstMatch(in: declaration, range: NSRange(declaration.startIndex..., in: declaration)),
              let pathRange = Range(match.range(at: 2), in: declaration)
                ?? Range(match.range(at: 3), in: declaration) else { return nil }
        let path = String(declaration[pathRange])
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }

        let override = Range(match.range(at: 1), in: declaration).map { String(declaration[$0]) }
        let overrideValue = override.flatMap { environment[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        let home = overrideValue.map { URL(fileURLWithPath: $0, isDirectory: true, relativeTo: root) }
            ?? root.appendingPathComponent(path, isDirectory: true)
        let normalizedHome = home.absoluteURL.standardizedFileURL

        // The supported build entry inherits the environment unless its verified local-cache branch applies.
        let globalBranch = [
            #"if [ -d "$HOME/.gradle/caches/modules-2" ]; then"#,
            #"export GRADLE_RO_DEP_CACHE="$HOME/.gradle/caches""#,
            "fi"
        ]
        let sharedDeclarations = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("export GRADLE_RO_DEP_CACHE=") }
        let globalRoot = userHome.appendingPathComponent(".gradle/caches/modules-2", isDirectory: true)
        let hasGlobalBranch = sharedDeclarations.count == 1 && lines.indices.dropLast(2).contains {
            lines[$0...($0+2)].map { $0.trimmingCharacters(in: .whitespaces) } == globalBranch
        }
        var isDirectory: ObjCBool = false
        let useGlobal = hasGlobalBranch && FileManager.default.fileExists(atPath: globalRoot.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
        let inheritedShared = sharedDeclarations.isEmpty || hasGlobalBranch ? environment["GRADLE_RO_DEP_CACHE"] : nil
        let sharedRoot = inheritedShared.flatMap { value in
            value.isEmpty ? nil : URL(fileURLWithPath: value, isDirectory: true, relativeTo: root)
                .appendingPathComponent("modules-2", isDirectory: true).absoluteURL.standardizedFileURL
        }
        let shared = try (useGlobal ? globalRoot : sharedRoot).map { try inspectShared($0, in: project) }
        return GradleProjectUsage(source: source, homeOverride: overrideValue == nil ? nil : override,
                                  home: projectLocation(normalizedHome, in: project),
                                  projectCache: projectLocation(normalizedHome.appendingPathComponent("caches", isDirectory: true),
                                                                in: project),
                                  sharedDependencies: shared, usesGlobalDependencyCache: useGlobal)
    }

    private static let homeDeclaration = try! NSRegularExpression(
        pattern: #"^export GRADLE_USER_HOME="(?:\$\{([A-Za-z_][A-Za-z0-9_]*):-\$PROJECT_DIR/([A-Za-z0-9_./-]+)\}|\$PROJECT_DIR/([A-Za-z0-9_./-]+))"$"#
    )

    private static func readScript(_ url: URL) -> String? {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        let limit = 32_768
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_flags & UInt32(SF_DATALESS) == 0, metadata.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func projectLocation(_ url: URL, in project: ProjectUsage) -> Location {
        let root = project.folders[0].url
        guard url.path.hasPrefix(root.path + "/") else {
            return Location(url: url, bytes: nil, note: L("项目范围外，未计入"))
        }
        guard let folder = project.folders.first(where: { $0.url.path == url.path }) else {
            var info = stat()
            let missing = url.path == url.resolvingSymlinksInPath().path &&
                lstat(url.path, &info) != 0 && errno == ENOENT
            return Location(url: url, bytes: nil, note: missing ? L("目录尚未创建") : L("未能盘点"))
        }
        return Location(url: url, bytes: folder.bytes,
                        note: project.reachedLimit ? L("部分统计") : nil)
    }

    private static func inspectShared(_ url: URL, in project: ProjectUsage) throws -> Location {
        if url.path.hasPrefix(project.folders[0].url.path + "/") {
            return projectLocation(url, in: project)
        }
        do {
            let usage = try ProjectUsage.scan(url, limit: 100_000)
            let note = usage.reachedLimit || usage.skipped > 0 ? L("部分统计") : nil
            return Location(url: url, bytes: usage.folders[0].bytes, note: note)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return Location(url: url, bytes: nil, note: L("未能盘点"))
        }
    }
}
