import XCTest
import AVFoundation
@testable import vidajary

final class TimestampTests: XCTestCase {

    // MARK: - Settings

    func testClipSettingRawValueRoundTrip() {
        for setting in ClipTimestampSetting.allCases {
            XCTAssertEqual(ClipTimestampSetting(rawValue: setting.rawValue), setting)
        }
        XCTAssertEqual(ClipTimestampSetting(rawValue: "garbage"), .project)
    }

    func testClipSettingResolution() {
        XCTAssertEqual(ClipTimestampSetting.project.resolved(projectFormat: .time), .time)
        XCTAssertNil(ClipTimestampSetting.project.resolved(projectFormat: nil))
        XCTAssertNil(ClipTimestampSetting.off.resolved(projectFormat: .time))
        XCTAssertEqual(ClipTimestampSetting.format(.date).resolved(projectFormat: nil), .date)
        XCTAssertEqual(ClipTimestampSetting.format(.date).resolved(projectFormat: .time), .date)
    }

    // MARK: - Segments

    func testSecondsFormatTicksEverySecond() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000.5) // half a second in
        let segs = TimestampOverlay.segments(format: .timeSeconds, wallClockStart: start, timelineStart: 10, duration: 3)
        // 0.5s remainder, then two full seconds, then 0.5s tail
        XCTAssertEqual(segs.count, 4)
        XCTAssertEqual(segs.first?.start ?? -1, 10, accuracy: 0.0001)
        XCTAssertEqual(segs.first?.end ?? -1, 10.5, accuracy: 0.0001)
        XCTAssertEqual(segs.last?.end ?? -1, 13, accuracy: 0.0001)
        XCTAssertEqual(Set(segs.map(\.text)).count, 4)
    }

    func testDateFormatIsOneSegmentPerDay() {
        let start = Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 12))!
        let segs = TimestampOverlay.segments(format: .date, wallClockStart: start, timelineStart: 0, duration: 120)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs[0].end, 120, accuracy: 0.0001)
    }

    func testMergeJoinsAdjacentEqualText() {
        let merged = TimestampOverlay.merged([
            TimestampSegment(start: 0, end: 2, text: "A"),
            TimestampSegment(start: 2, end: 5, text: "A"),
            TimestampSegment(start: 5, end: 6, text: "B"),
        ])
        XCTAssertEqual(merged, [
            TimestampSegment(start: 0, end: 5, text: "A"),
            TimestampSegment(start: 5, end: 6, text: "B"),
        ])
    }

    func testCompositionHonoursClipOverrides() async throws {
        let dir = FileManager.default.temporaryDirectory
        let url1 = dir.appendingPathComponent(UUID().uuidString + ".mov")
        let url2 = dir.appendingPathComponent(UUID().uuidString + ".mov")
        try makeTestVideo(at: url1, duration: 1.0, testCase: self)
        try makeTestVideo(at: url2, duration: 1.0, testCase: self)
        defer {
            try? FileManager.default.removeItem(at: url1)
            try? FileManager.default.removeItem(at: url2)
        }

        let clip1 = Clip(filename: url1.lastPathComponent, duration: 1.0, sortOrder: 0)
        let clip2 = Clip(filename: url2.lastPathComponent, duration: 1.0, sortOrder: 1)
        clip2.timestampSetting = .off

        let result = try await CompositionService.buildComposition(
            from: [clip1, clip2], in: dir, projectTimestampFormat: .date)
        XCTAssertFalse(result.timestampSegments.isEmpty)
        XCTAssertTrue(result.timestampSegments.allSatisfy { $0.end <= 1.0001 },
                      "Second clip opted out, so no segment should extend past the first clip")

        let none = try await CompositionService.buildComposition(from: [clip1, clip2], in: dir)
        XCTAssertTrue(none.timestampSegments.isEmpty)
    }

    // MARK: - Export

    func testExportBurnsTimestampIntoFrame() async throws {
        let dir = FileManager.default.temporaryDirectory
        let inputURL = dir.appendingPathComponent(UUID().uuidString + ".mov")
        try makeTestVideo(at: inputURL, duration: 1.0, testCase: self) // solid black frames
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let clip = Clip(filename: inputURL.lastPathComponent, duration: 1.0)
        let result = try await CompositionService.buildComposition(
            from: [clip], in: dir, projectTimestampFormat: .dateTime)
        let vc = try XCTUnwrap(result.videoComposition)
        let exportVC = TimestampOverlay.exportComposition(
            from: vc, segments: result.timestampSegments, position: .bottomRight)
        XCTAssertNotNil(exportVC.animationTool)
        XCTAssertNil(vc.animationTool, "Original composition must stay usable for AVPlayer")

        let outputURL = dir.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        try await ExportService.export(
            composition: result.composition, videoComposition: exportVC,
            audioMix: result.audioMix, to: outputURL)

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: outputURL))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: CMTime(value: 1, timescale: 2))

        let bottomRight = brightPixelCount(in: image, topHalf: false, rightHalf: true)
        let topLeft = brightPixelCount(in: image, topHalf: true, rightHalf: false)
        XCTAssertGreaterThan(bottomRight, 20, "Expected white timestamp text in the bottom-right corner")
        XCTAssertEqual(topLeft, 0)
    }

    private func brightPixelCount(in image: CGImage, topHalf: Bool, rightHalf: Bool) -> Int {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Bitmap memory is top row first.
        let rows = topHalf ? 0..<(h / 2) : (h / 2)..<h
        let cols = rightHalf ? (w / 2)..<w : 0..<(w / 2)
        var count = 0
        for y in rows {
            for x in cols {
                let i = (y * w + x) * 4
                if pixels[i] > 200 && pixels[i + 1] > 200 && pixels[i + 2] > 200 { count += 1 }
            }
        }
        return count
    }
}
