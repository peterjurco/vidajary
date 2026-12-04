import AVFoundation

/// What the composition needs to know about one clip file.
struct ClipAssetInfo {
    let asset: AVURLAsset
    let duration: CMTime
    let videoTrack: AVAssetTrack
    let audioTrack: AVAssetTrack?
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let frameRate: Float
}

/// Keeps clip files open with their track info loaded, so rebuilding the
/// preview after an edit doesn't reopen and re-read every clip in the project.
/// Clip files are never modified in place (new recordings and imports get new
/// UUID filenames), so an entry stays valid until the file is deleted.
final class ClipAssetCache {
    static let shared = ClipAssetCache()

    private var entries: [URL: Task<ClipAssetInfo?, Never>] = [:]

    /// Loads (or returns the cached) info for the clip file at `url`.
    /// Returns nil for missing or unreadable files; those aren't cached, so a
    /// file that appears later is picked up.
    func info(for url: URL) async -> ClipAssetInfo? {
        if let task = entries[url] {
            if let info = await task.value { return info }
            entries[url] = nil
        }
        let task = Task { await Self.load(url) }
        entries[url] = task
        let info = await task.value
        if info == nil, entries[url] == task { entries[url] = nil }
        return info
    }

    /// Loads info for several files at once.
    func prefetch(_ urls: [URL]) async {
        await withTaskGroup(of: Void.self) { group in
            for url in Set(urls) {
                group.addTask { _ = await self.info(for: url) }
            }
        }
    }

    func remove(_ url: URL) {
        entries[url]?.cancel()
        entries[url] = nil
    }

    private static func load(_ url: URL) async -> ClipAssetInfo? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration.seconds > 0,
                  let video = try await asset.loadTracks(withMediaType: .video).first
            else { return nil }
            let audio = try? await asset.loadTracks(withMediaType: .audio).first
            let (naturalSize, transform, frameRate) = try await video.load(
                .naturalSize, .preferredTransform, .nominalFrameRate
            )
            return ClipAssetInfo(
                asset: asset,
                duration: duration,
                videoTrack: video,
                audioTrack: audio,
                naturalSize: naturalSize,
                preferredTransform: transform,
                frameRate: frameRate
            )
        } catch {
            return nil
        }
    }
}
