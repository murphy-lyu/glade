import Darwin
import Foundation

enum AndroidImageContents {
    static func verifyInstalledImage(_ item: DevelopmentCleanupItem, at location: URL? = nil,
                                     against recovery: AndroidImageCatalog.RecoveryArchive) throws -> Bool {
        guard item.kind == .androidImage, item.canPreview, item.androidPackage == recovery.package,
              let directory = item.androidDirectory,
              let abi = recovery.package.id.split(separator: ";").last.map(String.init),
              try recovery.archive.verify(file: recovery.file) else { return false }
        let root = (location ?? URL(fileURLWithPath: item.path, isDirectory: true)).resolvingSymlinksInPath()
        guard AndroidImagePackage.DirectoryIdentity(root) == directory,
              let files = try archiveFiles(recovery.file, abi: abi),
              installedFiles(in: root) == files.union(["package.xml"]) else { return false }

        for name in files.sorted() {
            try Task.checkCancellation()
            let file = root.appendingPathComponent(name, isDirectory: false)
            guard try matches(file, archivedAs: abi + "/" + name, in: recovery.file) else { return false }
        }
        return AndroidImagePackage.DirectoryIdentity(root) == directory
            && installedFiles(in: root) == files.union(["package.xml"])
    }

    private static func archiveFiles(_ archive: URL, abi: String) throws -> Set<String>? {
        let (process, output) = try unzip(["-Z1", archive.path])
        defer { finish(process, output) }
        var listing = Data()
        while let bytes = try output.read(upToCount: 8192), !bytes.isEmpty {
            try Task.checkCancellation()
            guard listing.count + bytes.count <= 2_000_000 else { return nil }
            listing.append(bytes)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: listing, encoding: .utf8) else { return nil }
        let prefix = abi + "/"
        var files = Set<String>()
        for line in text.split(separator: "\n") {
            guard line.hasPrefix(prefix) else { return nil }
            var relative = String(line.dropFirst(prefix.count))
            if relative.isEmpty { continue }
            let isDirectory = relative.hasSuffix("/")
            if isDirectory { relative.removeLast() }
            guard safePath(relative) else { return nil }
            if !isDirectory, !files.insert(relative).inserted { return nil }
        }
        guard files.contains("source.properties"), files.contains("system.img"), !files.contains("package.xml") else { return nil }
        return files
    }

    private static func installedFiles(in root: URL) -> Set<String>? {
        // FileManager can spell /tmp as /private/tmp. Use the filesystem's canonical root.
        guard let path = realpath(root.path, nil) else { return nil }
        defer { free(path) }
        let prefix = String(cString: path) + "/"
        var complete = true
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
            errorHandler: { _, _ in complete = false; return false }) else { return nil }
        var files = Set<String>()
        var folders = Set<String>()
        for (index, entry) in walker.enumerated() {
            guard index < 50_000, let url = entry as? URL, url.path.hasPrefix(prefix) else { return nil }
            let relative = String(url.path.dropFirst(prefix.count))
            var info = stat()
            guard safePath(relative), lstat(url.path, &info) == 0,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: folders.insert(relative)
            case S_IFREG:
                guard info.st_nlink == 1, files.insert(relative).inserted else { return nil }
            default: return nil
            }
        }
        var impliedFolders = Set<String>()
        for file in files {
            var parent = (file as NSString).deletingLastPathComponent
            while !parent.isEmpty, impliedFolders.insert(parent).inserted {
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return complete && folders.isSubset(of: impliedFolders) ? files : nil
    }

    private static func safePath(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }
    }

    private static func matches(_ file: URL, archivedAs name: String, in archive: URL) throws -> Bool {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let local = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? local.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        let (process, output) = try unzip(["-p", archive.path, name])
        defer { finish(process, output) }
        while let bytes = try output.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            guard try local.read(upToCount: bytes.count) == bytes else { return false }
        }
        process.waitUntilExit()
        var after = stat()
        let remaining = try local.read(upToCount: 1) ?? Data()
        return process.terminationStatus == 0 && remaining.isEmpty
            && lstat(file.path, &after) == 0 && before.st_dev == after.st_dev && before.st_ino == after.st_ino
            && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private static func unzip(_ args: [String]) throws -> (Process, FileHandle) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = args
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        for name in ["UNZIP", "UNZIPOPT", "ZIPINFO", "ZIPINFOOPT"] { environment.removeValue(forKey: name) }
        process.environment = environment
        try process.run()
        return (process, output.fileHandleForReading)
    }

    private static func finish(_ process: Process, _ output: FileHandle) {
        try? output.close()
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
}
