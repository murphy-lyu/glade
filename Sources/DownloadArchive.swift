import Darwin
import Foundation

// The system SDK ships libarchive without Swift headers. Resolve only the read API;
// missing symbols, warnings, unsupported entries or an exceeded budget mean "keep".
enum DownloadArchive {
    private typealias Ptr = UnsafeMutableRawPointer
    private typealias Call = @convention(c) (Ptr) -> Int32
    private typealias Path = @convention(c) (Ptr) -> UnsafePointer<CChar>?

    static func destination(_ file: URL) -> URL {
        var stem = file.deletingPathExtension()
        if stem.pathExtension.lowercased() == "tar" { stem.deletePathExtension() }
        return stem
    }

    // Bind the streamed comparison to the exact extracted files used as evidence.
    struct Evidence {
        let root: URL
        var files: [(URL, CleanupIdentity)] = []

        func isCurrent() -> Bool {
            files.allSatisfy { url, identity in
                !Task.isCancelled && DownloadAudit.currentIdentity(url, under: root) == identity
            }
        }
    }

    static func matches(_ file: URL, root: URL, capture: (Evidence) -> Void = { _ in }) -> Bool {
        let stem = destination(file)
        var directory = stat()
        guard lstat(stem.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        guard let lib = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LOCAL | RTLD_NOW) else { return false }
        defer { dlclose(lib) }
        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            guard let address = dlsym(lib, name) else { return nil }
            return unsafeBitCast(address, to: type)
        }
        guard let create = symbol("archive_read_new", (@convention(c) () -> Ptr?).self),
              let release = symbol("archive_read_free", Call.self),
              let start = symbol("archive_read_open_fd", (@convention(c) (Ptr, Int32, Int) -> Int32).self),
              let next = symbol("archive_read_next_header", (@convention(c) (Ptr, UnsafeMutablePointer<Ptr?>) -> Int32).self),
              let readEntry = symbol("archive_read_data", (@convention(c) (Ptr, Ptr, Int) -> Int).self),
              let name = symbol("archive_entry_pathname_utf8", Path.self),
              let link = symbol("archive_entry_hardlink", Path.self),
              let encrypted = symbol("archive_entry_is_encrypted", Call.self),
              let type = symbol("archive_entry_filetype", (@convention(c) (Ptr) -> UInt16).self),
              let size = symbol("archive_entry_size", (@convention(c) (Ptr) -> Int64).self),
              let reader = create() else { return false }
        defer { _ = release(reader) }
        for format in ["format_zip", "format_tar", "format_7zip", "format_rar", "format_rar5",
                       "filter_gzip", "filter_xz", "filter_bzip2"] {
            _ = symbol("archive_read_support_" + format, Call.self)?(reader)
        }
        // Never extract to disk or allow external filter programs.
        let fd = DownloadAudit.localFile(file, under: root)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard start(reader, fd, 65536) == 0 else { return false }
        var paths = Set<String>()
        var total: Int64 = 0
        var entries = 0
        var evidence = Evidence(root: root)
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var data = [UInt8](repeating: 0, count: 65536)
        var local = data
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            var entry: Ptr?
            let code = next(reader, &entry)
            if code == 1 {
                guard !evidence.files.isEmpty, evidence.isCurrent() else { return false }
                capture(evidence)
                return true
            }
            guard code == 0, let entry, encrypted(entry) == 0, link(entry) == nil,
                  let path = name(entry).flatMap({ String(validatingUTF8: $0) }),
                  !path.hasPrefix("/"), !path.contains("\\"), path.utf8.count < 1024,
                  entries < 4096 else { return false }
            entries += 1
            var parts = path.split(separator: "/").map(String.init)
            if parts.first == "." { parts.removeFirst() }
            if parts.first == stem.lastPathComponent { parts.removeFirst() }
            guard parts.count < 24, !parts.contains(where: { $0 == ".." || $0 == "." || $0 == ".git" }) else { return false }
            if type(entry) == S_IFDIR {
                guard size(entry) == 0 else { return false }
                continue
            }
            guard type(entry) == S_IFREG, !parts.isEmpty, paths.insert(parts.joined(separator: "/").lowercased()).inserted,
                  size(entry) >= 0, size(entry) <= 1_073_741_824 - total else { return false }
            let target = parts.reduce(stem) { $0.appendingPathComponent($1, isDirectory: false) }
            let copy = DownloadAudit.localFile(target, under: root)
            guard copy >= 0 else { return false }
            defer { close(copy) }
            var info = stat()
            guard fstat(copy, &info) == 0, info.st_size == size(entry) else { return false }
            var offset: Int64 = 0
            while true {
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return false }
                let count = data.withUnsafeMutableBytes { readEntry(reader, $0.baseAddress!, $0.count) }
                if count == 0 { break }
                guard count > 0, offset + Int64(count) <= info.st_size,
                      read(copy, &local, count) == count, data.prefix(count).elementsEqual(local.prefix(count)) else { return false }
                offset += Int64(count)
            }
            guard offset == info.st_size else { return false }
            total += offset
            evidence.files.append((target, CleanupIdentity(info)))
        }
        return false
    }
}
