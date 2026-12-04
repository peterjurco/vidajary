import AVFoundation

struct CompositionResult {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition?
    var audioMix: AVMutableAudioMix?
    let clipRanges: [(id: UUID, start: CMTime, end: CMTime)]
    /// Timestamp text to show over the video, on the composition timeline.
    var timestampSegments: [TimestampSegment] = []
    /// Where each clip sits on the composition timeline.
    var timeline: [ClipTimelineEntry] = []
    /// Composition track holding the clips' own audio, if any clip has audio.
    var clipAudioTrackID: CMPersistentTrackID?
    /// Composition track holding the background music, if any.
    var musicTrackID: CMPersistentTrackID?
}

struct ClipTimelineEntry {
    let id: UUID
    let start: CMTime
    let end: CMTime
    let hasAudio: Bool
}

enum CompositionService {

    // URL-based overload used by tests — no clip metadata, no audio mix
    static func buildComposition(from clipURLs: [URL]) async throws -> CompositionResult {
        let composition = AVMutableComposition()
        guard !clipURLs.isEmpty else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        let audioTrack = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        )
        var audioInserted = false
        var cursor = CMTime.zero
        var renderSize: CGSize?
        var frameRate: Float = 30
        var clipInfos: [(timeRange: CMTimeRange, naturalSize: CGSize, preferredTransform: CGAffineTransform, rotationOverride: Int)] = []

        for url in clipURLs {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration.seconds > 0 else { continue }
            let timeRange = CMTimeRange(start: .zero, duration: duration)

            if let srcVideo = try await asset.loadTracks(withMediaType: .video).first {
                try videoTrack.insertTimeRange(timeRange, of: srcVideo, at: cursor)
                let naturalSize = try await srcVideo.load(.naturalSize)
                let preferredTransform = try await srcVideo.load(.preferredTransform)
                if renderSize == nil {
                    renderSize = finalDisplaySize(naturalSize: naturalSize, transform: preferredTransform, rotationOverride: 0)
                    frameRate = try await srcVideo.load(.nominalFrameRate)
                }
                clipInfos.append((
                    timeRange: CMTimeRange(start: cursor, duration: duration),
                    naturalSize: naturalSize,
                    preferredTransform: preferredTransform,
                    rotationOverride: 0
                ))
            }
            if let srcAudio = try await asset.loadTracks(withMediaType: .audio).first {
                try audioTrack?.insertTimeRange(timeRange, of: srcAudio, at: cursor)
                audioInserted = true
            }
            cursor = CMTimeAdd(cursor, duration)
        }

        if !audioInserted, let at = audioTrack { composition.removeTrack(at) }

        guard let renderSize, !clipInfos.isEmpty else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        let videoComposition = buildVideoComposition(
            videoTrack: videoTrack,
            clipInfos: clipInfos,
            renderSize: renderSize,
            frameRate: frameRate,
            totalDuration: cursor
        )

        return CompositionResult(composition: composition, videoComposition: videoComposition, audioMix: nil, clipRanges: [])
    }

    // Clip-based overload used by the app — full metadata support
    static func buildComposition(
        from clips: [Clip],
        in directory: URL,
        musicURL: URL? = nil,
        orientation: OutputOrientation = .auto,
        projectTimestampFormat: TimestampFormat? = nil
    ) async throws -> CompositionResult {
        let sortedClips = clips.sorted { $0.sortOrder < $1.sortOrder }
        let composition = AVMutableComposition()

        guard !sortedClips.isEmpty else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        let audioTrack = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        )

        // Open all clip files up front, in parallel. Files already opened by an
        // earlier build come straight from the cache.
        let cache = ClipAssetCache.shared
        await cache.prefetch(sortedClips.map { directory.appendingPathComponent($0.filename) })

        var audioInserted = false
        var cursor = CMTime.zero
        var renderSize: CGSize?
        var frameRate: Float = 30
        var clipInfos: [(timeRange: CMTimeRange, naturalSize: CGSize, preferredTransform: CGAffineTransform, rotationOverride: Int)] = []
        var timeline: [ClipTimelineEntry] = []
        var timestampSegments: [TimestampSegment] = []

        for clip in sortedClips {
            try Task.checkCancellation()
            let url = directory.appendingPathComponent(clip.filename)
            // Skip damaged or missing clips.
            guard let info = await cache.info(for: url) else { continue }
            let fullDuration = info.duration

            let trimStartTime = CMTimeMakeWithSeconds(clip.trimStart, preferredTimescale: 600)
            let trimEndSeconds = clip.trimEnd > 0 ? clip.trimEnd : fullDuration.seconds
            let trimEndTime = CMTimeMakeWithSeconds(trimEndSeconds, preferredTimescale: 600)
            let trimmedDuration = CMTimeSubtract(trimEndTime, trimStartTime)
            guard trimmedDuration.seconds > 0 else { continue }
            let sourceRange = CMTimeRange(start: trimStartTime, duration: trimmedDuration)

            guard (try? videoTrack.insertTimeRange(sourceRange, of: info.videoTrack, at: cursor)) != nil else { continue }

            if renderSize == nil {
                renderSize = orientation.apply(to: finalDisplaySize(
                    naturalSize: info.naturalSize,
                    transform: info.preferredTransform,
                    rotationOverride: clip.rotationOverride
                ))
                frameRate = info.frameRate
            }
            clipInfos.append((
                timeRange: CMTimeRange(start: cursor, duration: trimmedDuration),
                naturalSize: info.naturalSize,
                preferredTransform: info.preferredTransform,
                rotationOverride: clip.rotationOverride
            ))

            var hasAudio = false
            if let srcAudio = info.audioTrack,
               (try? audioTrack?.insertTimeRange(sourceRange, of: srcAudio, at: cursor)) != nil {
                audioInserted = true
                hasAudio = true
            }

            let clipStart = cursor
            cursor = CMTimeAdd(cursor, trimmedDuration)

            if let format = clip.timestampSetting.resolved(projectFormat: projectTimestampFormat) {
                timestampSegments += TimestampOverlay.segments(
                    format: format,
                    wallClockStart: clip.recordedAt.addingTimeInterval(clip.trimStart),
                    timelineStart: clipStart.seconds,
                    duration: trimmedDuration.seconds
                )
            }

            timeline.append(ClipTimelineEntry(id: clip.id, start: clipStart, end: cursor, hasAudio: hasAudio))
        }

        if !audioInserted, let at = audioTrack { composition.removeTrack(at) }

        // Music track
        var musicCompositionTrack: AVMutableCompositionTrack? = nil
        if let musicURL {
            let musicAsset = AVURLAsset(url: musicURL)
            if let srcMusic = try? await musicAsset.loadTracks(withMediaType: .audio).first,
               let musicDuration = try? await musicAsset.load(.duration) {
                let effectiveMusicDuration = CMTimeMinimum(musicDuration, cursor)
                let mt = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                )
                try? mt?.insertTimeRange(
                    CMTimeRange(start: .zero, duration: effectiveMusicDuration),
                    of: srcMusic, at: .zero
                )
                musicCompositionTrack = mt
            }
        }

        guard let renderSize, !clipInfos.isEmpty else {
            return CompositionResult(composition: composition, videoComposition: nil, audioMix: nil, clipRanges: [])
        }

        let videoComposition = buildVideoComposition(
            videoTrack: videoTrack,
            clipInfos: clipInfos,
            renderSize: renderSize,
            frameRate: frameRate,
            totalDuration: cursor
        )

        var result = CompositionResult(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: nil,
            clipRanges: timeline.map { (id: $0.id, start: $0.start, end: $0.end) },
            timestampSegments: TimestampOverlay.merged(timestampSegments)
        )
        result.timeline = timeline
        result.clipAudioTrackID = audioInserted ? audioTrack?.trackID : nil
        result.musicTrackID = musicCompositionTrack?.trackID
        result.audioMix = audioMix(for: result, clips: sortedClips)
        return result
    }

    /// Builds the volume automation for a composition from the clips' current
    /// volume settings. Volumes don't change the composition itself, so after a
    /// volume-only edit this can be applied to the existing player item.
    static func audioMix(for result: CompositionResult, clips: [Clip]) -> AVMutableAudioMix? {
        guard result.clipAudioTrackID != nil || result.musicTrackID != nil else { return nil }
        let volumes = Dictionary(clips.map { ($0.id, (clip: $0.clipVolume, music: $0.musicVolume)) },
                                 uniquingKeysWith: { a, _ in a })
        let entries = result.timeline.map { entry in
            (entry: entry, clipVolume: volumes[entry.id]?.clip ?? 1, musicVolume: volumes[entry.id]?.music ?? 1)
        }
        var params: [AVMutableAudioMixInputParameters] = []

        // Per-clip volume automation on the single merged audio track.
        // setVolume ramps between keyframes, so we pin each clip's volume just
        // before its boundary to make transitions instantaneous.
        if let trackID = result.clipAudioTrackID {
            let p = AVMutableAudioMixInputParameters()
            p.trackID = trackID
            let oneSample = CMTime(value: 1, timescale: 44100)
            for e in entries where e.entry.hasAudio {
                p.setVolume(e.clipVolume, at: e.entry.start)
                let pinTime = CMTimeSubtract(e.entry.end, oneSample)
                if CMTimeCompare(pinTime, e.entry.start) > 0 {
                    p.setVolume(e.clipVolume, at: pinTime)
                }
            }
            params.append(p)
        }

        // Music volume automation with 0.3s ramps at level-changing boundaries
        if let trackID = result.musicTrackID {
            let p = AVMutableAudioMixInputParameters()
            p.trackID = trackID
            let rampDuration = CMTimeMakeWithSeconds(0.3, preferredTimescale: 600)

            if let first = entries.first {
                p.setVolume(first.musicVolume, at: .zero)
            }
            for i in entries.indices.dropFirst() {
                let prev = entries[i - 1]
                let curr = entries[i]
                if prev.musicVolume != curr.musicVolume {
                    p.setVolumeRamp(
                        fromStartVolume: prev.musicVolume,
                        toEndVolume: curr.musicVolume,
                        timeRange: CMTimeRange(start: curr.entry.start, duration: rampDuration)
                    )
                }
            }
            params.append(p)
        }

        let mix = AVMutableAudioMix()
        mix.inputParameters = params
        return mix
    }

    // MARK: - Private helpers

    private static func buildVideoComposition(
        videoTrack: AVMutableCompositionTrack,
        clipInfos: [(timeRange: CMTimeRange, naturalSize: CGSize, preferredTransform: CGAffineTransform, rotationOverride: Int)],
        renderSize: CGSize,
        frameRate: Float,
        totalDuration: CMTime
    ) -> AVMutableVideoComposition {
        let vc = AVMutableVideoComposition()
        vc.renderSize = renderSize
        let safeFrameRate = max(1, Int32(frameRate.rounded()))
        vc.frameDuration = CMTime(value: 1, timescale: safeFrameRate)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: totalDuration)

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        for info in clipInfos {
            let t = fitTransform(
                naturalSize: info.naturalSize,
                preferredTransform: info.preferredTransform,
                rotationOverride: info.rotationOverride,
                renderSize: renderSize
            )
            layerInstruction.setTransform(t, at: info.timeRange.start)
        }

        instruction.layerInstructions = [layerInstruction]
        vc.instructions = [instruction]
        return vc
    }

    static func orientedSize(naturalSize: CGSize, transform: CGAffineTransform) -> CGSize {
        let isRotated = abs(transform.b) > 0.5
        return isRotated
            ? CGSize(width: naturalSize.height, height: naturalSize.width)
            : naturalSize
    }

    static func finalDisplaySize(naturalSize: CGSize, transform: CGAffineTransform, rotationOverride: Int) -> CGSize {
        let oriented = orientedSize(naturalSize: naturalSize, transform: transform)
        let swapDimensions = (rotationOverride / 90) % 2 != 0
        return swapDimensions
            ? CGSize(width: oriented.height, height: oriented.width)
            : oriented
    }

    // Maps natural video coords -> composition render coords, incorporating
    // preferredTransform (camera orientation) + rotationOverride + scale/center.
    static func fitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        rotationOverride: Int,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let oriented = orientedSize(naturalSize: naturalSize, transform: preferredTransform)
        let angle = CGFloat(rotationOverride) * .pi / 180.0
        let swapDimensions = (rotationOverride / 90) % 2 != 0
        let finalSize: CGSize = swapDimensions
            ? CGSize(width: oriented.height, height: oriented.width)
            : oriented
        let scale = min(renderSize.width / finalSize.width, renderSize.height / finalSize.height)
        let cx = oriented.width / 2
        let cy = oriented.height / 2
        let correctionX = finalSize.width / 2 - cx
        let correctionY = finalSize.height / 2 - cy
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: -cx, y: -cy))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: cx + correctionX, y: cy + correctionY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (renderSize.width - finalSize.width * scale) / 2.0,
                y: (renderSize.height - finalSize.height * scale) / 2.0
            ))
    }
}
