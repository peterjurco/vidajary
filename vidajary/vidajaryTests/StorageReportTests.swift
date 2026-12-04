import XCTest
@testable import vidajary

final class StorageReportTests: XCTestCase {

    func testFindsUnusedMissingAndTempFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clips = root.appendingPathComponent("clips")
        let tmp = root.appendingPathComponent("tmp")
        try fm.createDirectory(at: clips, withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("folder"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data(count: 1000).write(to: clips.appendingPathComponent("used.mov"))
        try Data(count: 300).write(to: clips.appendingPathComponent("song.m4a"))
        try Data(count: 5000).write(to: clips.appendingPathComponent("orphan.mov"))
        try Data(count: 200).write(to: clips.appendingPathComponent("small-orphan.mov"))
        try Data(count: 700).write(to: tmp.appendingPathComponent("failed-export.mov"))
        try Data(count: 50).write(to: tmp.appendingPathComponent("folder/a"))
        try Data(count: 60).write(to: tmp.appendingPathComponent("folder/b"))

        let report = StorageReport.make(
            projectFiles: [
                (name: "Trip", files: ["used.mov", "song.m4a", "gone.mov"]),
                (name: "Empty", files: []),
            ],
            clipsDirectory: clips,
            tempDirectory: tmp
        )

        XCTAssertEqual(report.projects, [.init(name: "Trip", bytes: 1300), .init(name: "Empty", bytes: 0)])
        XCTAssertEqual(report.unusedClipFiles, [.init(name: "orphan.mov", bytes: 5000),
                                                .init(name: "small-orphan.mov", bytes: 200)])
        XCTAssertEqual(report.unusedBytes, 5200)
        XCTAssertEqual(report.missingFiles, ["gone.mov"])
        XCTAssertEqual(report.tempItems, [.init(name: "failed-export.mov", bytes: 700),
                                          .init(name: "folder", bytes: 110)])
        // Read-only: nothing was deleted.
        XCTAssertTrue(fm.fileExists(atPath: clips.appendingPathComponent("orphan.mov").path))
        XCTAssertTrue(report.text.contains("orphan.mov"))
    }
}
