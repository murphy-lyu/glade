import AppKit

// Uses Shadefall's versioned SF Symbols name catalog.
enum MenuBarSymbolCatalog {
    private static let favorites = [
        "internaldrive", "externaldrive", "sparkles", "square.stack.3d.up", "tray.full",
        "folder", "archivebox", "magnifyingglass", "gauge", "wand.and.stars", "hammer",
        "shippingbox", "trash", "arrow.down.to.line", "doc.on.doc", "memorychip", "clock",
        "gearshape", "wrench.and.screwdriver", "terminal", "line.3.horizontal.decrease",
    ]

    private static let aliases: [String: [String]] = [
        "磁盘": ["drive"], "硬盘": ["drive"], "存储": ["drive", "tray", "archivebox"],
        "文件": ["doc", "folder"], "堆叠": ["stack"], "清理": ["trash", "sparkles", "wand"],
        "垃圾桶": ["trash"], "搜索": ["magnifyingglass"], "扫描": ["magnifyingglass", "scope"],
        "工具": ["wrench", "hammer"], "星星": ["star", "sparkle"], "终端": ["terminal"],
        "disk": ["drive"], "cleanup": ["trash", "sparkles", "wand"], "search": ["magnifyingglass"],
    ]

    private static let catalog: [String] = {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let url = Bundle.main.url(forResource: "SF-Symbol-Names", withExtension: "txt")
        let source = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let candidates = source.split(separator: "\n").compactMap { row -> String? in
            let fields = row.split(separator: "\t")
            guard fields.count == 2 else { return nil }
            let version = fields[1].split(separator: ".").compactMap { Int($0) }
            guard version.count == 2,
                  (version[0], version[1]) <= (system.majorVersion, system.minorVersion) else { return nil }
            return String(fields[0])
        }
        let available = Set(candidates)
        let promoted = favorites.filter { available.contains($0) || MenuBarIcon.symbolImage(named: $0) != nil }
        let promotedNames = Set(promoted)
        return promoted + candidates.filter { !promotedNames.contains($0) }
    }()

    static func names(query: String) -> [String] {
        let query = query.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !query.isEmpty else { return catalog }
        let terms = query.split(separator: " ").map { term in
            let term = String(term)
            return aliases[term, default: []] + [term]
        }
        var results = catalog.filter { name in
            terms.allSatisfy { group in group.contains(where: name.contains) }
        }
        if let exact = results.firstIndex(of: query) {
            results.insert(results.remove(at: exact), at: 0)
        } else if MenuBarIcon.symbolImage(named: query) != nil {
            results.insert(query, at: 0)
        }
        return results
    }
}
