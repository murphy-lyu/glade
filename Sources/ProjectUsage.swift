import Darwin
import Foundation

struct ProjectUsage: Sendable {
    struct Row: Codable, Identifiable, Sendable {
        var id: String { name }
        let name: String
        let bytes: Int64
        let folder: Int?
    }

    struct Folder: Sendable {
        let url: URL
        let parent: Int?
        var bytes: Int64
        var children: [Int] = []
        var largestFiles: [Row] = []
        var fileCount = 0
        var markers: Set<String> = []
        var packageCount = 0
    }

    let folders: [Folder]
    let skipped: Int
    let reachedLimit: Bool
    let incomplete: Bool
    let identity: String
    var isPartial: Bool { reachedLimit || incomplete }

    func rows(in index: Int) -> [Row] {
        let folder = folders[index]
        return (folder.children.map {
            Row(name: folders[$0].url.lastPathComponent, bytes: folders[$0].bytes, folder: $0)
        } + folder.largestFiles).sorted(by: Self.largerFirst)
    }

    static func scan(_ selection: URL, limit: Int = 1_000_000) throws -> ProjectUsage {
        let root = selection.standardizedFileURL
        var info = stat()
        guard root.isFileURL, root.path == root.resolvingSymlinksInPath().path,
              lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                NSLocalizedDescriptionKey: L("请选择可读取的本地项目目录。")
            ])
        }

        let device = info.st_dev
        let identity = "\(device):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        let fm = FileManager.default
        var folders = [Folder(url: root, parent: nil, bytes: Int64(info.st_blocks) * 512)]
        var identities = [info.st_ino]
        var links = Set<ino_t>()
        var skipped = 0
        var entries = 0
        var index = 0
        var reachedLimit = false
        var incomplete = false

        scanFolders: while index < folders.count {
            try Task.checkCancellation()
            let folder = folders[index].url
            guard lstat(folder.path, &info) == 0, info.st_dev == device, info.st_ino == identities[index],
                  info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else {
                skipped += 1
                incomplete = true
                index += 1
                continue
            }
            guard let children = fm.enumerator(at: folder, includingPropertiesForKeys: [],
                                               options: [.skipsSubdirectoryDescendants],
                                               errorHandler: { _, _ in
                skipped += 1
                incomplete = true
                return false
            }) else {
                skipped += 1
                incomplete = true
                index += 1
                continue
            }
            for case let url as URL in children {
                try Task.checkCancellation()
                guard entries < limit else {
                    reachedLimit = true
                    break scanFolders
                }
                entries += 1
                guard lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else {
                    skipped += 1
                    incomplete = true
                    continue
                }
                guard info.st_dev == device else { skipped += 1; continue }
                let bytes = Int64(info.st_blocks) * 512
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    let childIndex = folders.count
                    folders[index].children.append(childIndex)
                    // Preserve the selected path spelling when Foundation rewrites an enumerated URL.
                    let childURL = folder.appendingPathComponent(url.lastPathComponent, isDirectory: true)
                    folders.append(Folder(url: childURL, parent: index, bytes: bytes))
                    identities.append(info.st_ino)
                case S_IFREG:
                    let name = url.lastPathComponent
                    if Self.markers.contains(name) { folders[index].markers.insert(name) }
                    if info.st_nlink > 1 && !links.insert(info.st_ino).inserted { continue }
                    if ["apk", "aab", "aar", "ipa", "dmg"].contains(url.pathExtension.lowercased()) {
                        folders[index].packageCount += 1
                    }
                    folders[index].bytes += bytes
                    folders[index].fileCount += 1
                    let row = Row(name: url.lastPathComponent, bytes: bytes, folder: nil)
                    if folders[index].largestFiles.count < 30 {
                        folders[index].largestFiles.append(row)
                        folders[index].largestFiles.sort(by: largerFirst)
                    } else if let smallest = folders[index].largestFiles.last, largerFirst(row, smallest) {
                        folders[index].largestFiles[29] = row
                        folders[index].largestFiles.sort(by: largerFirst)
                    }
                default:
                    skipped += 1
                }
            }
            index += 1
        }
        for child in folders.indices.reversed() {
            if let parent = folders[child].parent {
                folders[parent].bytes += folders[child].bytes
            }
        }
        return ProjectUsage(folders: folders, skipped: skipped, reachedLimit: reachedLimit,
                            incomplete: incomplete, identity: identity)
    }

    private static let markers: Set<String> = [
        ".git", "config.ini", "system.img", "product.img", "userdata.img", "package.xml",
        "source.properties", "package.json", "package-lock.json", "pnpm-lock.yaml",
        "yarn.lock", "bun.lock", "bun.lockb", "Info.plist", "mapping.txt"
    ]

    private static func largerFirst(_ lhs: Row, _ rhs: Row) -> Bool {
        lhs.bytes == rhs.bytes ? lhs.name < rhs.name : lhs.bytes > rhs.bytes
    }
}
