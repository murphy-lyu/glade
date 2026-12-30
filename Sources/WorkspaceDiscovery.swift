import Darwin
import Foundation

// Explicit foreground scans only. Do not use these roots for scheduled checks.
// Local to one sequential foreground inspection, never used to authorize a move.
// Cache only visible listings, bounded independently of the scan budget.
final class ScanListings {
    private var listings = [String: [URL]]()
    private var remaining = 24_000
    func visible(_ url: URL) throws -> [URL] {
        try Task.checkCancellation()
        guard WorkspaceDiscovery.directory(url) else { throw CocoaError(.fileReadNoPermission) }
        if let result = listings[url.path] { return result }
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])
        if files.count < remaining {
            remaining -= files.count + 1
            listings[url.path] = files
        }
        return files
    }
}

enum WorkspaceDiscovery {
    static let skipped: Set<String> = ["node_modules","vendor","Pods","DerivedData","build","target","dist","out","SigningKeys","Library"]
    static let packages: Set<String> = ["app","bundle","framework","xcarchive","dSYM","avd","photoslibrary","xcodeproj","xcworkspace","pkg"]

    static func roots(_ home: URL) -> [URL] {
        var issues = [String:String]()
        return roots(home, listings: ScanListings(), issues: &issues)
    }

    static func roots(_ home: URL, listings: ScanListings, issues: inout [String:String]) -> [URL] {
        let excluded: Set<String> = ["Applications","Downloads","Desktop","Pictures","Movies","Music","Public","Sites"]
        guard let children = try? listings.visible(home) else {
            issues[home.path] = L("数据不完整")
            return []
        }
        return children.filter {
            !excluded.contains($0.lastPathComponent) && !packages.contains($0.pathExtension) &&
            !skipped.contains($0.lastPathComponent) && directory($0)
        }.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ url: URL) -> (Int,String) {
        (["Developer","Documents","Projects","IdeaProjects"].firstIndex(of: url.lastPathComponent) ?? 4, url.path)
    }

    static func directory(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR && s.st_uid == geteuid()
            && s.st_flags & UInt32(SF_DATALESS) == 0 && !url.pathComponents.contains("..")
            && url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    }

    static func scan(home: URL, project: URL?) -> GitRepositoryInventory {
        var issues = [String:String]()
        return scan(home: home, project: project, issues: &issues)
    }

    static func scan(home: URL, project: URL?, issues: inout [String:String], listings: ScanListings = ScanListings()) -> GitRepositoryInventory {
        var result = GitRepositoryInventory()
        var pending = roots(home, listings: listings, issues: &issues)
        if let project, directory(project) { pending.insert(project, at: 0) }
        var seen = Set<String>()
        var cursor = 0
        while cursor < pending.count {
            let dir = pending[cursor]
            cursor += 1
            guard !Task.isCancelled, seen.count < 48_000, result.repositories.count < 640 else {
                issues[dir.path] = L("已达到目录扫描上限")
                result.limited = true
                break
            }
            guard seen.insert(dir.path).inserted else { continue }
            if GitRepositoryInventory.hasRepositoryMarker(dir) {
                result.repositories.append(.init(root: dir))
                continue
            }
            guard let entries = try? listings.visible(dir) else {
                issues[dir.path] = L("数据不完整")
                result.limited = true
                continue
            }
            let names = Set(entries.map(\.lastPathComponent))
            let manifest = !names.isDisjoint(with: ["settings.gradle","settings.gradle.kts","Package.swift","Cargo.toml","go.mod","pom.xml"])
                || (names.contains("package.json") && !names.isDisjoint(with: ["src","package-lock.json","yarn.lock","pnpm-lock.yaml"]))
                || entries.contains { $0.pathExtension == "xcodeproj" && FileManager.default.fileExists(atPath: $0.appendingPathComponent("project.pbxproj").path) }
            if manifest {
                result.repositories.append(.init(root: dir))
                continue
            }
            for child in entries where !skipped.contains(child.lastPathComponent) && !packages.contains(child.pathExtension) {
                if Task.isCancelled { return result }
                guard directory(child) else { continue }
                // Stop at conventional source leaves and generated Xcode trees, not arbitrary folder depth.
                if ["Intermediates.noindex","Products"].contains(child.lastPathComponent),
                   dir.lastPathComponent == "Build" { continue }
                if ["java","kotlin","res"].contains(child.lastPathComponent),
                   ["main","test","androidTest"].contains(dir.lastPathComponent),
                   dir.deletingLastPathComponent().lastPathComponent == "src" { continue }
                if pending.count >= 64_000 {
                    issues[dir.path] = L("已达到目录扫描上限")
                    result.limited = true
                    continue
                }
                pending.append(child)
            }
        }
        return result.sorted()
    }
}
