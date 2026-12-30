import Darwin
import Foundation

struct GitRepository: Identifiable, Sendable {
    let root: URL

    var id: URL { root }
}

struct GitRepositoryInventory: Sendable {
    static let backgroundLocations = ["Developer", "IdeaProjects", "Projects"]
    static let searchLocations = ["Developer", "Documents/Projects", "IdeaProjects", "Projects"]
    var repositories: [GitRepository] = []
    var limited = false

    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser, projectRoot: URL?,
                     locations: [String] = searchLocations) -> Self {
        let roots = locations.map { home.appendingPathComponent($0, isDirectory: true) }
        let excluded: Set<String> = ["build", "dist", "node_modules", "vendor", "Pods", "DerivedData"]
        var inventory = Self()
        var found = Set<URL>()

        func include(_ url: URL) {
            guard found.insert(url).inserted else { return }
            inventory.repositories.append(GitRepository(root: url))
        }

        if let projectRoot, safeDirectory(projectRoot), hasRepositoryMarker(projectRoot) {
            include(projectRoot)
        }
        var remaining = 6_000
        for root in roots where safeDirectory(root) {
            var pending: [(URL, Int)] = [(root, 0)]
            while let (directory, depth) = pending.popLast() {
                guard inventory.repositories.count < 80 else {
                    inventory.limited = true
                    return inventory.sorted()
                }
                if hasRepositoryMarker(directory) {
                    include(directory)
                    continue
                }
                guard depth < 3 else { continue }
                guard let children = FileManager.default.enumerator(
                    at: directory, includingPropertiesForKeys: nil,
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
                    errorHandler: { _, _ in inventory.limited = true; return true }
                ) else {
                    inventory.limited = true
                    continue
                }
                for case let child as URL in children {
                    if remaining == 0 {
                        inventory.limited = true
                        return inventory.sorted()
                    }
                    remaining -= 1
                    guard !excluded.contains(child.lastPathComponent), safeDirectory(child) else { continue }
                    pending.append((child, depth + 1))
                }
            }
        }
        return inventory.sorted()
    }

    func sorted() -> Self {
        var result = self
        result.repositories.sort {
            let order = $0.root.lastPathComponent.localizedStandardCompare($1.root.lastPathComponent)
            if order == .orderedSame { return $0.root.path < $1.root.path }
            return order == .orderedAscending
        }
        return result
    }

    private static func safeDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_flags & UInt32(SF_DATALESS) == 0
            && url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    }

    private static func hasRepositoryMarker(_ directory: URL) -> Bool {
        let marker = directory.appendingPathComponent(".git")
        var info = stat()
        guard lstat(marker.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            var head = stat()
            let headURL = marker.appendingPathComponent("HEAD")
            guard lstat(headURL.path, &head) == 0, head.st_mode & S_IFMT == S_IFREG else { return false }
            return true
        case S_IFREG:
            // A linked worktree keeps a gitdir pointer. Do not follow that path.
            let fd = open(marker.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var current = stat()
            guard fstat(fd, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino else { return false }
            var prefix = [UInt8](repeating: 0, count: 8)
            guard Darwin.read(fd, &prefix, prefix.count) == prefix.count,
                  prefix.elementsEqual("gitdir: ".utf8) else { return false }
            return true
        default:
            return false
        }
    }
}
