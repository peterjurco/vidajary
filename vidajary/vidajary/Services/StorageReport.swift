import Foundation

/// Finds files in the app's storage that no project uses. Read-only: it never deletes anything.
struct StorageReport {
    struct Item: Equatable {
        let name: String
        let bytes: Int64
    }

    /// Size of each project's own files (clips shared by duplicates counted once).
    var projects: [Item] = []
    /// Files in the clips folder that no clip or music setting refers to.
    var unusedClipFiles: [Item] = []
    /// Everything in the temporary folder (failed exports, unfinished imports…).
    var tempItems: [Item] = []
    /// Files a project refers to that aren't on disk.
    var missingFiles: [String] = []

    var unusedBytes: Int64 { unusedClipFiles.reduce(0) { $0 + $1.bytes } }
    var tempBytes: Int64 { tempItems.reduce(0) { $0 + $1.bytes } }

    /// - Parameter projectFiles: each project's name and the filenames it uses
    ///   (clip files and its music file).
    static func make(
        projectFiles: [(name: String, files: Set<String>)],
        clipsDirectory: URL,
        tempDirectory: URL
    ) -> StorageReport {
        let fm = FileManager.default
        var report = StorageReport()
        let onDisk = Set((try? fm.contentsOfDirectory(atPath: clipsDirectory.path)) ?? [])
        let used = projectFiles.reduce(into: Set<String>()) { $0.formUnion($1.files) }

        report.projects = projectFiles.map { project in
            Item(name: project.name, bytes: totalSize(of: project.files, in: clipsDirectory))
        }
        report.unusedClipFiles = onDisk.subtracting(used)
            .filter { $0 != ".DS_Store" }
            .map { Item(name: $0, bytes: size(of: clipsDirectory.appendingPathComponent($0))) }
            .sorted { $0.bytes > $1.bytes }
        report.missingFiles = used.subtracting(onDisk).sorted()
        report.tempItems = ((try? fm.contentsOfDirectory(atPath: tempDirectory.path)) ?? [])
            .map { Item(name: $0, bytes: size(of: tempDirectory.appendingPathComponent($0))) }
            .sorted { $0.bytes > $1.bytes }
        return report
    }

    /// Human-readable summary for the Xcode console.
    var text: String {
        var lines = ["=== LEFTOVER FILES ==="]
        lines.append("Projects:")
        for p in projects { lines.append("  \(p.name)  \(Self.format(p.bytes))") }
        lines.append("Unused files in clips/: \(unusedClipFiles.count), \(Self.format(unusedBytes))")
        for f in unusedClipFiles { lines.append("  \(f.name)  \(Self.format(f.bytes))") }
        lines.append("Temporary folder: \(tempItems.count) items, \(Self.format(tempBytes))")
        for f in tempItems { lines.append("  \(f.name)  \(Self.format(f.bytes))") }
        if !missingFiles.isEmpty {
            lines.append("Used by a project but missing on disk: \(missingFiles.count)")
            for f in missingFiles { lines.append("  \(f)") }
        }
        lines.append("======================")
        return lines.joined(separator: "\n")
    }

    nonisolated static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Total size of the named files in `directory`; missing files count as 0.
    nonisolated static func totalSize(of files: Set<String>, in directory: URL) -> Int64 {
        files.reduce(Int64(0)) { $0 + size(of: directory.appendingPathComponent($1)) }
    }

    /// Size of a file, or the total of everything inside a folder.
    nonisolated private static func size(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return 0 }
        if values.isDirectory == true {
            guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
            var total: Int64 = 0
            for case let child as URL in e {
                let v = try? child.resourceValues(forKeys: Set(keys))
                if v?.isDirectory != true { total += Int64(v?.fileSize ?? 0) }
            }
            return total
        }
        return Int64(values.fileSize ?? 0)
    }
}
