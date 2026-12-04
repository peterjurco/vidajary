import XCTest
import SwiftData
@testable import vidajary

final class ArchiveServiceTests: XCTestCase {

    override func tearDown() {
        ArchiveService.zip64Threshold = 0xFFFFFFFF
    }

    /// Exports a project whose clip spans several 4 MB copy chunks, imports it
    /// back, and checks the clip bytes and edits survive the round trip.
    func testExportImportRoundTrip() throws {
        try roundTrip(keepCopyAs: "zip-check-plain.zip")
    }

    /// Same round trip with every size and offset written as ZIP64, the way
    /// archives over 4 GB are written, without needing 4 GB of test data.
    func testExportImportRoundTripZip64() throws {
        ArchiveService.zip64Threshold = 0
        try roundTrip(keepCopyAs: "zip-check-zip64.zip")
    }

    /// Duplicated clips share one file; the archive must store it only once.
    func testExportStoresSharedClipFileOnce() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Project.self, Clip.self, configurations: config)
        let context = ModelContext(container)

        let filename = UUID().uuidString + ".mov"
        let clipURL = clipsDirectory().appendingPathComponent(filename)
        let archiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".zip")
        defer {
            try? FileManager.default.removeItem(at: clipURL)
            try? FileManager.default.removeItem(at: archiveURL)
        }
        let clipSize = 1024 * 1024
        try Data(count: clipSize).write(to: clipURL)

        let project = Project(name: "Duplicates")
        for i in 0..<3 {
            project.clips.append(Clip(filename: filename, duration: 5, sortOrder: i))
        }
        context.insert(project)
        try context.save()

        try ArchiveService.export(project: project, to: archiveURL)

        let archiveSize = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? Int
        )
        XCTAssertLessThan(archiveSize, clipSize * 2)
        let bytes = try Data(contentsOf: archiveURL)
        let pathBytes = Data("clips/\(filename)".utf8)
        var count = 0
        var start = bytes.startIndex
        while let r = bytes.range(of: pathBytes, in: start..<bytes.endIndex) {
            count += 1
            start = r.upperBound
        }
        // Once in the local header, once in the central directory.
        XCTAssertEqual(count, 2)
    }

    private func roundTrip(keepCopyAs copyName: String) throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Project.self, Clip.self, configurations: config)
        let context = ModelContext(container)

        let dir = clipsDirectory()
        let filename = UUID().uuidString + ".mov"
        let clipURL = dir.appendingPathComponent(filename)
        let archiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".zip")
        defer {
            try? FileManager.default.removeItem(at: clipURL)
            try? FileManager.default.removeItem(at: archiveURL)
        }

        // 9 MB + a bit of non-repeating bytes, so a misplaced chunk would show.
        var bytes = [UInt8](repeating: 0, count: 9 * 1024 * 1024 + 123)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ i >> 13) }
        let original = Data(bytes)
        try original.write(to: clipURL)

        let project = Project(name: "Round trip")
        let clip = Clip(filename: filename, duration: 12, sortOrder: 0)
        clip.trimStart = 1.5
        clip.clipVolume = 0.4
        project.clips.append(clip)
        context.insert(project)
        try context.save()

        try ArchiveService.export(project: project, to: archiveURL)
        // Left in the simulator's tmp folder so the archive can be checked with
        // other zip tools after the run.
        let copyURL = FileManager.default.temporaryDirectory.appendingPathComponent(copyName)
        try? FileManager.default.removeItem(at: copyURL)
        try? FileManager.default.copyItem(at: archiveURL, to: copyURL)

        // Import only extracts clips that aren't already on disk.
        try FileManager.default.removeItem(at: clipURL)
        context.delete(project)
        try context.save()

        try ArchiveService.importArchive(from: archiveURL, context: context)

        let imported = try XCTUnwrap(context.fetch(FetchDescriptor<Project>()).first)
        XCTAssertEqual(imported.name, "Round trip")
        let importedClip = try XCTUnwrap(imported.clips.first)
        XCTAssertEqual(importedClip.filename, filename)
        XCTAssertEqual(importedClip.trimStart, 1.5)
        XCTAssertEqual(importedClip.clipVolume, 0.4)
        XCTAssertEqual(try Data(contentsOf: clipURL), original)
    }
}
