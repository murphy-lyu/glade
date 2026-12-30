import Foundation

let fm = FileManager.default
let objectHeader = Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0])
// Foundation can shorten /private/var back to /var, which O_NOFOLLOW_ANY rejects.
let tempPath = realpath(NSTemporaryDirectory(), nil)!
let root = URL(fileURLWithPath: String(cString: tempPath), isDirectory: true)
    .appendingPathComponent("glade-derived-data-check-\(UUID())", isDirectory: true)
free(tempPath)
try fm.createDirectory(at: root, withIntermediateDirectories: false)
defer { try? fm.removeItem(at: root) }

func createProject(_ name: String, metadata: Bool = true) throws -> URL {
    let workspace = root.appendingPathComponent("\(name).xcodeproj", isDirectory: true)
    try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
    let project = root.appendingPathComponent("DerivedData/\(name)", isDirectory: true)
    let output = project.appendingPathComponent("Build/Intermediates.noindex", isDirectory: true)
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    try objectHeader.write(to: output.appendingPathComponent("Example.o"))
    if metadata {
        let info = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace.path],
                                                      format: .binary, options: 0)
        try info.write(to: project.appendingPathComponent("info.plist"))
    }
    return output
}

let known = try createProject("Known")
precondition(XcodeBuildArtifacts.verifiedWorkspace(for: known, allowed: [root]) != nil)
precondition(XcodeBuildArtifacts.verifiedWorkspace(for: known, allowed: [root.appendingPathComponent("Developer")]) == nil)
try Data("ordinary file with an object extension".utf8).write(to: known.appendingPathComponent("Keep.o"))
try objectHeader.write(to: known.appendingPathComponent("Shared.o"))
try fm.linkItem(at: known.appendingPathComponent("Shared.o"), to: root.appendingPathComponent("Shared.o"))
_ = try createProject("MissingMetadata", metadata: false)
let protectedOutput = try createProject("HasArchive")
try fm.createDirectory(at: protectedOutput.appendingPathComponent("Keep.xcarchive"), withIntermediateDirectories: false)
let linkedOutput = try createProject("HasLink")
try fm.createSymbolicLink(at: linkedOutput.appendingPathComponent("File.o"),
                          withDestinationURL: protectedOutput.appendingPathComponent("Example.o"))

// The foreground scanner takes Foundation-normalized roots, just like the app.
let results = try XcodeBuildArtifacts.scan(root: root.appendingPathComponent("DerivedData", isDirectory: true).resolvingSymlinksInPath())
precondition(results.count == 4)
precondition(results.filter(\.canPreview).map(\.title) == ["Known"], "\(results.map { ($0.title, $0.canPreview, $0.path) })")
precondition(results.first(where: { $0.title == "Known" })?.xcodePreview?.files.map(\.relativePath) == ["Example.o"])
precondition(results.first(where: { $0.title == "Known" })?.bytes ?? 0 > 0)
if let fixturePath = CommandLine.arguments.dropFirst().first {
    let fixture = URL(fileURLWithPath: fixturePath, isDirectory: true).resolvingSymlinksInPath()
    let realBuild = try XcodeBuildArtifacts.scan(root: fixture.appendingPathComponent("DerivedData", isDirectory: true))
    precondition(realBuild.count == 1 && realBuild.first?.canPreview == true,
                 "The isolated Xcode build should be recognized: \(realBuild.map(\.recommendation))")
    if let destinationPath = CommandLine.arguments.dropFirst(2).first {
        try JSONEncoder().encode(realBuild).write(to: URL(fileURLWithPath: destinationPath))
    }
}
print("Xcode build checks passed")
