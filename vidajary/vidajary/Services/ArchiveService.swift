import Foundation
import SwiftData
import zlib

// MARK: - Metadata

struct ProjectArchiveMetadata: Codable {
    var version: Int = 1
    var projectName: String
    var musicFilename: String?
    var saveClipsToLibrary: Bool
    var outputOrientation: String?
    var timestampFormat: String?
    var timestampPosition: String?
    var clips: [ClipMetadata]

    struct ClipMetadata: Codable {
        var filename: String
        var duration: TimeInterval
        var recordedAt: Date
        var sortOrder: Int
        var rotationOverride: Int
        var trimStart: TimeInterval
        var trimEnd: TimeInterval
        var clipVolume: Float
        var musicVolume: Float
        var timestampSetting: String?
    }
}

// MARK: - Service

enum ArchiveService {
    private static let chunkSize = 4 * 1024 * 1024 // 4 MB
    /// Sizes and offsets at or above this are stored as ZIP64 (64-bit) values.
    /// Lowered by tests to exercise ZIP64 without writing 4 GB of data.
    static var zip64Threshold: UInt64 = 0xFFFFFFFF

    // MARK: - Export

    /// Writes a standard ZIP archive to outputURL.
    /// Layout: metadata.json | clips/<filename> … | music/<filename>
    static func export(project: Project, to outputURL: URL) throws {
        let dir = clipsDirectory()
        let sortedClips = project.clips.sorted { $0.sortOrder < $1.sortOrder }

        let metadata = ProjectArchiveMetadata(
            projectName: project.name,
            musicFilename: project.musicFilename,
            saveClipsToLibrary: project.saveClipsToLibrary,
            outputOrientation: project.outputOrientationRaw,
            timestampFormat: project.timestampFormatRaw,
            timestampPosition: project.timestampPositionRaw,
            clips: sortedClips.map {
                .init(filename: $0.filename, duration: $0.duration,
                      recordedAt: $0.recordedAt, sortOrder: $0.sortOrder,
                      rotationOverride: $0.rotationOverride, trimStart: $0.trimStart,
                      trimEnd: $0.trimEnd, clipVolume: $0.clipVolume, musicVolume: $0.musicVolume,
                      timestampSetting: $0.timestampSettingRaw)
            }
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        let metaJSON = try encoder.encode(metadata)

        // Collect file entries: (zip path, source URL or nil for in-memory data)
        struct FileEntry {
            let zipPath: String
            let url: URL?
            let data: Data?
        }
        var entries: [FileEntry] = [FileEntry(zipPath: "metadata.json", url: nil, data: metaJSON)]
        // Duplicated clips share one file; store it once.
        var addedClipFiles = Set<String>()
        for clip in sortedClips where addedClipFiles.insert(clip.filename).inserted {
            let u = dir.appendingPathComponent(clip.filename)
            if FileManager.default.fileExists(atPath: u.path) {
                entries.append(FileEntry(zipPath: "clips/\(clip.filename)", url: u, data: nil))
            }
        }
        if let music = project.musicFilename {
            let u = dir.appendingPathComponent(music)
            if FileManager.default.fileExists(atPath: u.path) {
                entries.append(FileEntry(zipPath: "music/\(music)", url: u, data: nil))
            }
        }

        try? FileManager.default.removeItem(at: outputURL)
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw ArchiveError.writeFailed
        }
        let out = try FileHandle(forWritingTo: outputURL)
        defer { try? out.close() }

        // Central directory info collected while writing local entries
        struct CDEntry {
            let zipPath: String
            let crc: UInt32
            let size: UInt64
            let localOffset: UInt64
            let dosTime: UInt16
            let dosDate: UInt16
        }
        var cdEntries: [CDEntry] = []

        let (dosDate, dosTime) = currentDosDateTime()

        for entry in entries {
            let localOffset = try out.offset()
            let nameData = Data(entry.zipPath.utf8)

            // Sizes are known up front (in-memory data, or the file's size on disk),
            // so the local header carries them and only the CRC is patched in after
            // the data is written. Files of 4 GB or more get a ZIP64 extra field.
            let size: UInt64
            if let data = entry.data {
                size = UInt64(data.count)
            } else if let url = entry.url {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            } else {
                size = 0
            }
            let localZip64 = size >= zip64Threshold

            try out.write(contentsOf: sig(0x04034b50))
            try out.write(contentsOf: le16(localZip64 ? 45 : 20))  // version needed
            try out.write(contentsOf: le16(0))           // general purpose flags
            try out.write(contentsOf: le16(0))           // compression: STORE
            try out.write(contentsOf: le16(dosTime))
            try out.write(contentsOf: le16(dosDate))
            let crcOffset = try out.offset()
            try out.write(contentsOf: le32(0))           // CRC, patched below
            try out.write(contentsOf: le32(localZip64 ? 0xFFFFFFFF : UInt32(size)))  // compressed size
            try out.write(contentsOf: le32(localZip64 ? 0xFFFFFFFF : UInt32(size)))  // uncompressed size
            try out.write(contentsOf: le16(UInt16(nameData.count)))
            try out.write(contentsOf: le16(localZip64 ? 20 : 0))  // extra field length
            try out.write(contentsOf: nameData)
            if localZip64 {
                try out.write(contentsOf: le16(0x0001))  // ZIP64 extended information
                try out.write(contentsOf: le16(16))
                try out.write(contentsOf: le64(size))    // uncompressed size
                try out.write(contentsOf: le64(size))    // compressed size
            }

            // File data — stream and accumulate CRC
            var crc: uLong = zlib.crc32(0, nil, 0)
            var written: UInt64 = 0

            if let data = entry.data {
                data.withUnsafeBytes { ptr in
                    crc = zlib.crc32(crc, ptr.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(data.count))
                }
                try out.write(contentsOf: data)
                written = UInt64(data.count)
            } else if let url = entry.url {
                let inp = try FileHandle(forReadingFrom: url)
                defer { try? inp.close() }
                // Each chunk is read in its own autorelease pool. Without it the
                // chunks aren't freed until the whole export finishes, so memory
                // grows to the size of the project and iOS kills the app.
                var done = false
                while !done {
                    try autoreleasepool {
                        let chunk = try inp.read(upToCount: chunkSize) ?? Data()
                        if chunk.isEmpty { done = true; return }
                        chunk.withUnsafeBytes { ptr in
                            crc = zlib.crc32(crc, ptr.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(chunk.count))
                        }
                        try out.write(contentsOf: chunk)
                        written += UInt64(chunk.count)
                    }
                }
            }
            // The header already promised `size` bytes.
            guard written == size else { throw ArchiveError.writeFailed }

            let finalCRC = UInt32(crc & 0xFFFFFFFF)
            let end = try out.offset()
            try out.seek(toOffset: crcOffset)
            try out.write(contentsOf: le32(finalCRC))
            try out.seek(toOffset: end)

            cdEntries.append(CDEntry(zipPath: entry.zipPath, crc: finalCRC, size: written,
                                     localOffset: localOffset, dosTime: dosTime, dosDate: dosDate))
        }

        // Central directory. Values that don't fit in 32 bits are written as
        // 0xFFFFFFFF and stored in a ZIP64 extra field instead, in the order
        // the format requires: uncompressed size, compressed size, offset.
        let cdOffset = try out.offset()
        for cd in cdEntries {
            let nameData = Data(cd.zipPath.utf8)
            let sizeZip64 = cd.size >= zip64Threshold
            let offsetZip64 = cd.localOffset >= zip64Threshold
            var extra = Data()
            if sizeZip64 { extra += le64(cd.size) + le64(cd.size) }
            if offsetZip64 { extra += le64(cd.localOffset) }
            if !extra.isEmpty { extra = le16(0x0001) + le16(UInt16(extra.count)) + extra }
            let needed: UInt16 = extra.isEmpty ? 20 : 45

            try out.write(contentsOf: sig(0x02014b50))
            try out.write(contentsOf: le16(0x0300 | needed)) // version made by: Unix
            try out.write(contentsOf: le16(needed))      // version needed
            try out.write(contentsOf: le16(0))           // general purpose flags
            try out.write(contentsOf: le16(0))           // STORE
            try out.write(contentsOf: le16(cd.dosTime))
            try out.write(contentsOf: le16(cd.dosDate))
            try out.write(contentsOf: le32(cd.crc))
            try out.write(contentsOf: le32(sizeZip64 ? 0xFFFFFFFF : UInt32(cd.size)))
            try out.write(contentsOf: le32(sizeZip64 ? 0xFFFFFFFF : UInt32(cd.size)))
            try out.write(contentsOf: le16(UInt16(nameData.count)))
            try out.write(contentsOf: le16(UInt16(extra.count)))
            try out.write(contentsOf: le16(0))           // comment
            try out.write(contentsOf: le16(0))           // disk start
            try out.write(contentsOf: le16(0))           // internal attrs
            try out.write(contentsOf: le32(0))           // external attrs
            try out.write(contentsOf: le32(offsetZip64 ? 0xFFFFFFFF : UInt32(cd.localOffset)))
            try out.write(contentsOf: nameData)
            try out.write(contentsOf: extra)
        }
        let cdEnd = try out.offset()
        let cdSize = cdEnd - cdOffset
        let count = UInt64(cdEntries.count)

        let endZip64 = count >= 0xFFFF || cdSize >= zip64Threshold || cdOffset >= zip64Threshold
        if endZip64 {
            // ZIP64 end of central directory record
            try out.write(contentsOf: sig(0x06064b50))
            try out.write(contentsOf: le64(44))          // size of the rest of this record
            try out.write(contentsOf: le16(0x0300 | 45)) // version made by
            try out.write(contentsOf: le16(45))          // version needed
            try out.write(contentsOf: le32(0))           // this disk
            try out.write(contentsOf: le32(0))           // disk with CD
            try out.write(contentsOf: le64(count))       // entries on this disk
            try out.write(contentsOf: le64(count))       // entries total
            try out.write(contentsOf: le64(cdSize))
            try out.write(contentsOf: le64(cdOffset))
            // ZIP64 end of central directory locator
            try out.write(contentsOf: sig(0x07064b50))
            try out.write(contentsOf: le32(0))           // disk with the ZIP64 record
            try out.write(contentsOf: le64(cdEnd))       // offset of the ZIP64 record
            try out.write(contentsOf: le32(1))           // total disks
        }

        // End of central directory
        try out.write(contentsOf: sig(0x06054b50))
        try out.write(contentsOf: le16(0))               // disk number
        try out.write(contentsOf: le16(0))               // disk with CD
        try out.write(contentsOf: le16(endZip64 ? 0xFFFF : UInt16(count)))
        try out.write(contentsOf: le16(endZip64 ? 0xFFFF : UInt16(count)))
        try out.write(contentsOf: le32(endZip64 ? 0xFFFFFFFF : UInt32(cdSize)))
        try out.write(contentsOf: le32(endZip64 ? 0xFFFFFFFF : UInt32(cdOffset)))
        try out.write(contentsOf: le16(0))               // comment length
    }

    // MARK: - Import

    static func importArchive(from inputURL: URL, context: ModelContext) throws {
        let dir = clipsDirectory()
        let handle = try FileHandle(forReadingFrom: inputURL)
        defer { try? handle.close() }

        // Locate end-of-central-directory by scanning backwards for its signature
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw ArchiveError.invalidFormat }

        var eocdOffset: UInt64? = nil
        let scanBack = min(fileSize, UInt64(65536 + 22))
        try handle.seek(toOffset: fileSize - scanBack)
        let tail = handle.readData(ofLength: Int(scanBack))
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[i] == 0x50, tail[i+1] == 0x4B, tail[i+2] == 0x05, tail[i+3] == 0x06 {
                eocdOffset = fileSize - scanBack + UInt64(i)
                break
            }
        }
        guard let eocdOffset else { throw ArchiveError.invalidFormat }

        try handle.seek(toOffset: eocdOffset)
        let eocdData = handle.readData(ofLength: 22)
        guard eocdData.count == 22 else { throw ArchiveError.truncated }

        var cdCount  = UInt64(eocdData.le16(at: 10))
        var cdSize   = UInt64(eocdData.le32(at: 12))
        var cdOffset = UInt64(eocdData.le32(at: 16))

        // ZIP64: the real values are in the ZIP64 end record, found through the
        // locator that sits right before the regular end record.
        if cdCount == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF, eocdOffset >= 20 {
            try handle.seek(toOffset: eocdOffset - 20)
            let locator = handle.readData(ofLength: 20)
            if locator.count == 20, locator.le32(at: 0) == 0x07064b50 {
                try handle.seek(toOffset: locator.le64(at: 8))
                let record = handle.readData(ofLength: 56)
                guard record.count == 56, record.le32(at: 0) == 0x06064b50 else {
                    throw ArchiveError.invalidFormat
                }
                cdCount  = record.le64(at: 32)
                cdSize   = record.le64(at: 40)
                cdOffset = record.le64(at: 48)
            }
        }
        guard cdOffset + cdSize <= fileSize else { throw ArchiveError.truncated }

        // Read central directory
        try handle.seek(toOffset: cdOffset)
        let cdData = handle.readData(ofLength: Int(cdSize))

        struct CDRecord {
            let zipPath: String
            let size: UInt64
            let localOffset: UInt64
        }
        var records: [CDRecord] = []
        var pos = 0
        for _ in 0..<cdCount {
            guard pos + 46 <= cdData.count else { break }
            guard cdData[pos] == 0x50, cdData[pos+1] == 0x4B,
                  cdData[pos+2] == 0x01, cdData[pos+3] == 0x02 else { break }
            var compSize   = UInt64(cdData.le32(at: pos + 20))
            let uncompSize = UInt64(cdData.le32(at: pos + 24))
            let nameLen    = Int(cdData.le16(at: pos + 28))
            let extraLen   = Int(cdData.le16(at: pos + 30))
            let commentLen = Int(cdData.le16(at: pos + 32))
            var localOff   = UInt64(cdData.le32(at: pos + 42))
            let nameStart  = pos + 46
            guard nameStart + nameLen + extraLen <= cdData.count else { break }
            let nameData   = cdData.subdata(in: nameStart ..< nameStart + nameLen)
            let zipPath    = String(data: nameData, encoding: .utf8) ?? ""

            // ZIP64 extra field: 64-bit values for whichever fields are 0xFFFFFFFF,
            // in the order uncompressed size, compressed size, local header offset.
            var e = nameStart + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd {
                let id = cdData.le16(at: e)
                let len = Int(cdData.le16(at: e + 2))
                if id == 0x0001 {
                    var v = e + 4
                    if uncompSize == 0xFFFFFFFF, v + 8 <= e + 4 + len { v += 8 }
                    if compSize == 0xFFFFFFFF, v + 8 <= e + 4 + len { compSize = cdData.le64(at: v); v += 8 }
                    if localOff == 0xFFFFFFFF, v + 8 <= e + 4 + len { localOff = cdData.le64(at: v) }
                    break
                }
                e += 4 + len
            }

            records.append(CDRecord(zipPath: zipPath, size: compSize, localOffset: localOff))
            pos += 46 + nameLen + extraLen + commentLen
        }

        guard !records.isEmpty else { throw ArchiveError.invalidFormat }

        // Helper: read a file entry from the zip into destURL (nil = return Data)
        func extractEntry(_ record: CDRecord, to destURL: URL? = nil) throws -> Data? {
            try handle.seek(toOffset: record.localOffset)
            let lhPrefix = handle.readData(ofLength: 30)
            guard lhPrefix.count == 30,
                  lhPrefix[0] == 0x50, lhPrefix[1] == 0x4B,
                  lhPrefix[2] == 0x03, lhPrefix[3] == 0x04 else { throw ArchiveError.invalidFormat }
            let nameLen  = lhPrefix.le16(at: 26)
            let extraLen = lhPrefix.le16(at: 28)
            handle.readData(ofLength: Int(nameLen) + Int(extraLen)) // skip name + extra

            if let dest = destURL {
                try? FileManager.default.removeItem(at: dest)
                guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
                    throw ArchiveError.writeFailed
                }
                let out = try FileHandle(forWritingTo: dest)
                defer { try? out.close() }
                var remaining = Int(record.size)
                while remaining > 0 {
                    // Own autorelease pool per chunk, so memory stays flat (see export).
                    try autoreleasepool {
                        let chunk = try handle.read(upToCount: min(remaining, chunkSize)) ?? Data()
                        guard !chunk.isEmpty else { throw ArchiveError.truncated }
                        try out.write(contentsOf: chunk)
                        remaining -= chunk.count
                    }
                }
                return nil
            } else {
                return handle.readData(ofLength: Int(record.size))
            }
        }

        // Find and decode metadata.json
        guard let metaRecord = records.first(where: { $0.zipPath == "metadata.json" }),
              let metaData = try extractEntry(metaRecord) else {
            throw ArchiveError.invalidFormat
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(ProjectArchiveMetadata.self, from: metaData)

        // Extract clip files
        for clipMeta in metadata.clips {
            if let record = records.first(where: { $0.zipPath == "clips/\(clipMeta.filename)" }) {
                let dest = dir.appendingPathComponent(clipMeta.filename)
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try extractEntry(record, to: dest)
                }
            }
        }

        // Extract music file
        if let music = metadata.musicFilename,
           let record = records.first(where: { $0.zipPath == "music/\(music)" }) {
            let dest = dir.appendingPathComponent(music)
            if !FileManager.default.fileExists(atPath: dest.path) {
                try extractEntry(record, to: dest)
            }
        }

        // Reconstruct SwiftData model
        let project = Project(name: metadata.projectName)
        project.musicFilename = metadata.musicFilename
        project.saveClipsToLibrary = metadata.saveClipsToLibrary
        if let raw = metadata.outputOrientation { project.outputOrientationRaw = raw }
        project.timestampFormatRaw = metadata.timestampFormat
        if let raw = metadata.timestampPosition { project.timestampPositionRaw = raw }

        for m in metadata.clips {
            let clip = Clip(filename: m.filename, duration: m.duration,
                            sortOrder: m.sortOrder, recordedAt: m.recordedAt)
            clip.rotationOverride = m.rotationOverride
            clip.trimStart = m.trimStart
            clip.trimEnd = m.trimEnd
            clip.clipVolume = m.clipVolume
            clip.musicVolume = m.musicVolume
            if let raw = m.timestampSetting { clip.timestampSettingRaw = raw }
            project.clips.append(clip)
        }
        context.insert(project)
        try context.save()
    }

    // MARK: - Zip helpers

    private static func sig(_ v: UInt32) -> Data { le32(v) }
    private static func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
    private static func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
    private static func le64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }

    private static func currentDosDateTime() -> (date: UInt16, time: UInt16) {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(0, (c.year ?? 1980) - 1980)
        let date = UInt16((year << 9) | ((c.month ?? 1) << 5) | (c.day ?? 1))
        let time = UInt16(((c.hour ?? 0) << 11) | ((c.minute ?? 0) << 5) | ((c.second ?? 0) >> 1))
        return (date, time)
    }

    // MARK: - Errors

    enum ArchiveError: LocalizedError {
        case invalidFormat, truncated, writeFailed
        var errorDescription: String? {
            switch self {
            case .invalidFormat: return "Not a valid Vidajary archive."
            case .truncated: return "The archive appears to be incomplete."
            case .writeFailed: return "Not enough storage space on this device. Free up some space and try again."
            }
        }
    }
}

// MARK: - Data parsing helpers

private extension Data {
    func le16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return subdata(in: offset..<offset+2).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
    }
    func le32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return subdata(in: offset..<offset+4).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    }
    func le64(at offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        return subdata(in: offset..<offset+8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
    }
}
