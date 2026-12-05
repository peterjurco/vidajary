import SwiftUI
import AVKit
import AVFoundation
import SwiftData

struct PreviewView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    var project: Project

    @State private var player: AVPlayer?
    @State private var isExporting = false
    @State private var exportProgress: Float = 0
    @State private var showExportSuccess = false
    @State private var exportError: String?
    @State private var showLibraryPicker = false
    @State private var showMusicPickerSheet = false
    @State private var isPlaying = false
    @State private var isRebuildingPlayer = false
    @State private var isImporting = false
    @State private var thumbnails: [UUID: UIImage] = [:]
    @State private var isEditing = false
    @State private var clipToEdit: Clip?
    @State private var currentClipID: UUID?
    @State private var timeObserverToken: Any?
    @State private var rebuildTask: Task<Void, Never>?
    @State private var clipRanges: [(id: UUID, start: CMTime, end: CMTime)] = []
    @State private var timestampSegments: [TimestampSegment] = []
    @State private var currentTimestampText: String?
    @State private var renderSize: CGSize = .zero
    /// Inputs and result of the last preview build, used to skip rebuilds
    /// when nothing that affects the composition changed.
    @State private var lastBuildKey: BuildKey?
    @State private var lastMixKey: [MixKey] = []
    @State private var lastResult: CompositionResult?
    /// Which file and rotation each cached thumbnail was made from.
    @State private var thumbnailKeys: [UUID: String] = [:]

    var sortedClips: [Clip] {
        project.clips.sorted { $0.sortOrder < $1.sortOrder }
    }

    /// Clips as shown in the list: newest (last in the video) on top.
    var displayedClips: [Clip] {
        Array(sortedClips.reversed())
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 44, height: 44)
                    }
                    Spacer()
                    Button { isEditing.toggle() } label: {
                        Image(systemName: isEditing ? "checkmark.circle" : "arrow.up.arrow.down")
                            .font(.system(size: 20))
                            .foregroundStyle(isEditing ? .white : .white.opacity(0.6))
                    }
                    .disabled(sortedClips.isEmpty)
                    Menu {
                        Picker("Output Orientation", selection: Binding(
                            get: { project.outputOrientation },
                            set: { setOutputOrientation($0) }
                        )) {
                            ForEach(OutputOrientation.allCases) { o in
                                Label(o.label, systemImage: o.systemImage).tag(o)
                            }
                        }
                    } label: {
                        Image(systemName: project.outputOrientation == .portrait
                              ? "rectangle.portrait" : "rectangle")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(width: 36, height: 44)
                    }
                    .disabled(isExporting)
                    timestampMenu
                    Button { showMusicPickerSheet = true } label: {
                        Image(systemName: "music.note")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Button { showLibraryPicker = true } label: {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .disabled(isImporting)
                }
                .padding(.horizontal, 12)

                ZStack {
                    if let player {
                        VideoPlayer(player: player)
                            .frame(height: 260)
                            .overlay {
                                TimestampOverlayView(
                                    text: currentTimestampText,
                                    renderSize: renderSize,
                                    position: project.timestampPosition
                                )
                            }
                    } else {
                        Color.black.frame(height: 260)
                    }

                    if isRebuildingPlayer {
                        Color.black.opacity(0.5).frame(height: 260)
                        VStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text("Generating preview…")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    } else if !isPlaying && !sortedClips.isEmpty {
                        Button {
                            player?.play()
                            isPlaying = true
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(.black.opacity(0.4))
                                    .frame(width: 64, height: 64)
                                Image(systemName: "play.fill")
                                    .font(.system(size: 26))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                }

                // Clip list with swipe-to-delete
                if isImporting {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text("Importing videos…")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if sortedClips.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "film")
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(0.25))
                        VStack(spacing: 4) {
                            Text("No clips yet")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("Add videos from your library to get started")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.5))
                                .multilineTextAlignment(.center)
                        }
                        Button {
                            showLibraryPicker = true
                        } label: {
                            Label("Add from Library", systemImage: "plus.circle")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(isImporting)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        List {
                            ForEach(displayedClips) { clip in
                                clipRow(clip)
                            }
                            .onDelete(perform: deleteClips)
                            .onMove(perform: reorderClips)
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .background(Color.black)
                        .frame(maxHeight: .infinity)
                        .environment(\.editMode, .constant(isEditing ? .active : .inactive))
                        .onChange(of: currentClipID) { _, newID in
                            guard let id = newID else { return }
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                }

                Button {
                    Task { await exportVideo() }
                } label: {
                    GeometryReader { geo in
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(.white.opacity(0.15))
                            if isExporting {
                                HStack(spacing: 0) {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(.white.opacity(0.3))
                                        .frame(width: geo.size.width * CGFloat(exportProgress))
                                    Spacer(minLength: 0)
                                }
                                .animation(.easeInOut(duration: 0.15), value: exportProgress)
                            }
                            if isExporting {
                                Text("Exporting… \(Int(exportProgress * 100))%")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.white)
                            } else {
                                Text("Export to Library")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .disabled(isExporting || sortedClips.isEmpty)
            }
        }
        .task {
            initializeSortOrdersIfNeeded()
            scheduleRebuildPlayer()
        }
        .onAppear {
            Task { await detectOrientationFromFirstClip() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { _ in
            isPlaying = false
        }
        .onDisappear {
            rebuildTask?.cancel()
            rebuildTask = nil
            stopTimeObserver()
            applyOrientation(landscape: false)
        }
        .alert("Saved to Library", isPresented: $showExportSuccess) {
            Button("OK") {}
        }
        .alert("Export Failed", isPresented: .init(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK") { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        .fullScreenCover(item: $clipToEdit) { clip in
            ClipEditView(
                clip: clip,
                clipURL: clipsDirectory().appendingPathComponent(clip.filename),
                project: project
            )
            .onDisappear {
                scheduleRebuildPlayer()
            }
        }
        .sheet(isPresented: $showMusicPickerSheet) {
            MusicPickerSheet(project: project) {
                scheduleRebuildPlayer()
            }
        }
        .sheet(isPresented: $showLibraryPicker) {
            LibraryPickerView { clips in
                guard !clips.isEmpty else {
                    isImporting = false
                    return
                }
                let sorted = clips.sorted { $0.2 < $1.2 }
                let baseOrder = project.clips.count
                for (i, (url, duration, creationDate)) in sorted.enumerated() {
                    let clip = Clip(filename: url.lastPathComponent, duration: duration, sortOrder: baseOrder + i, recordedAt: creationDate)
                    project.clips.append(clip)
                }
                project.lastRecordedAt = Date()
                try? context.save()
                isImporting = false
                scheduleRebuildPlayer()
            } onDismissed: {
                showLibraryPicker = false
            } onImportStarted: {
                isImporting = true
            }
        }
    }

    private func scheduleRebuildPlayer() {
        rebuildTask?.cancel()
        rebuildTask = Task {
            await rebuildPlayer()
            guard !Task.isCancelled else { return }
            await refreshThumbnails()
        }
    }

    /// Everything about the project that changes the composition's video or
    /// timing. Volumes are tracked separately because they only affect the audio mix.
    private struct BuildKey: Equatable {
        struct ClipKey: Equatable {
            let id: UUID
            let filename: String
            let trimStart: TimeInterval
            let trimEnd: TimeInterval
            let rotation: Int
            let timestamp: String
        }
        let clips: [ClipKey]
        let music: String?
        let orientation: OutputOrientation
        let timestampFormat: TimestampFormat?
    }

    private struct MixKey: Equatable {
        let id: UUID
        let clipVolume: Float
        let musicVolume: Float
    }

    private func currentBuildKey() -> BuildKey {
        BuildKey(
            clips: sortedClips.map {
                .init(id: $0.id, filename: $0.filename, trimStart: $0.trimStart, trimEnd: $0.trimEnd,
                      rotation: $0.rotationOverride, timestamp: $0.timestampSettingRaw)
            },
            music: project.musicFilename,
            orientation: project.outputOrientation,
            timestampFormat: project.timestampFormat
        )
    }

    private func currentMixKey() -> [MixKey] {
        sortedClips.map { MixKey(id: $0.id, clipVolume: $0.clipVolume, musicVolume: $0.musicVolume) }
    }

    private func rebuildPlayer() async {
        guard !sortedClips.isEmpty else {
            stopTimeObserver()
            player = nil
            clipRanges = []
            lastBuildKey = nil
            lastResult = nil
            isEditing = false
            return
        }

        let buildKey = currentBuildKey()
        let mixKey = currentMixKey()

        // Nothing that affects the video changed: keep the current player item,
        // and if only volumes changed, swap in a new audio mix.
        if buildKey == lastBuildKey, let result = lastResult, let item = player?.currentItem {
            if mixKey != lastMixKey {
                item.audioMix = CompositionService.audioMix(for: result, clips: sortedClips)
                lastMixKey = mixKey
            }
            return
        }

        stopTimeObserver()
        let preservedTime = player?.currentTime()
        isRebuildingPlayer = true
        // A cancelled build was replaced by a newer one, which owns the spinner.
        defer { if !Task.isCancelled { isRebuildingPlayer = false } }
        do {
            let musicURL = project.musicFilename.map { clipsDirectory().appendingPathComponent($0) }
            let result = try await CompositionService.buildComposition(
                from: sortedClips,
                in: clipsDirectory(),
                musicURL: musicURL,
                orientation: project.outputOrientation,
                projectTimestampFormat: project.timestampFormat
            )
            guard !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: result.composition)
            item.videoComposition = result.videoComposition
            item.audioMix = result.audioMix
            if let existingPlayer = player {
                existingPlayer.replaceCurrentItem(with: item)
            } else {
                player = AVPlayer(playerItem: item)
            }
            if let time = preservedTime, time.isValid, time.seconds > 0 {
                await player?.seek(to: time)
            }
            clipRanges = result.clipRanges
            timestampSegments = result.timestampSegments
            renderSize = result.videoComposition?.renderSize ?? .zero
            lastBuildKey = buildKey
            lastMixKey = mixKey
            lastResult = result
            currentTimestampText = TimestampOverlay.text(
                at: player?.currentTime().seconds ?? 0, in: timestampSegments)
            isPlaying = false
            startTimeObserver()
        } catch is CancellationError {
            return
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func startTimeObserver() {
        stopTimeObserver()
        guard let player else { return }
        let ranges = clipRanges
        let segments = timestampSegments
        let interval = CMTime(value: 1, timescale: 10)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            currentTimestampText = TimestampOverlay.text(at: time.seconds, in: segments)
            let found = ranges.first {
                CMTimeCompare(time, $0.start) >= 0 && CMTimeCompare(time, $0.end) < 0
            }
            currentClipID = found?.id ?? ranges.last?.id
        }
    }

    private func stopTimeObserver() {
        guard let token = timeObserverToken else { return }
        player?.removeTimeObserver(token)
        timeObserverToken = nil
    }

    /// Generates thumbnails only for clips that don't have one yet, or whose
    /// file or rotation changed since theirs was made. Runs after the preview
    /// is ready, so it never holds up the "Generating preview" spinner.
    private func refreshThumbnails() async {
        let dir = clipsDirectory()
        let clips = sortedClips
        let liveIDs = Set(clips.map(\.id))
        for id in thumbnails.keys where !liveIDs.contains(id) {
            thumbnails[id] = nil
            thumbnailKeys[id] = nil
        }
        // Clips that share a file and rotation (duplicates) share a thumbnail.
        var made: [String: UIImage] = [:]
        for clip in clips {
            if Task.isCancelled { return }
            let key = "\(clip.filename)|\(clip.rotationOverride)"
            if thumbnailKeys[clip.id] == key, thumbnails[clip.id] != nil { continue }
            if let image = made[key] {
                thumbnails[clip.id] = image
                thumbnailKeys[clip.id] = key
                continue
            }
            let asset = AVURLAsset(url: dir.appendingPathComponent(clip.filename))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 120, height: 80)
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                let image = UIImage(cgImage: cgImage)
                let final = clip.rotationOverride == 0 ? image : image.rotated(by: clip.rotationOverride)
                thumbnails[clip.id] = final
                thumbnailKeys[clip.id] = key
                made[key] = final
            } catch {
                // Skip clips where thumbnail generation fails
            }
        }
    }

    /// Exports the whole project (with music) to the Photos library.
    private func exportVideo() async {
        await export(clips: sortedClips, includeMusic: true, creationDate: nil)
    }

    /// Renders a single clip with its edits (trim, rotation, volume, timestamp),
    /// without project music, and saves it to the Photos library.
    private func saveClipToLibrary(_ clip: Clip) async {
        player?.pause()
        isPlaying = false
        // File it in Photos at the moment the kept part of the clip was recorded.
        await export(
            clips: [clip],
            includeMusic: false,
            creationDate: clip.recordedAt.addingTimeInterval(clip.trimStart)
        )
    }

    private func export(clips: [Clip], includeMusic: Bool, creationDate: Date?) async {
        guard !isExporting, !clips.isEmpty else { return }
        isExporting = true
        exportProgress = 0
        // Keep the screen awake so auto-lock can't suspend the export mid-render.
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            isExporting = false
            exportProgress = 0
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            let musicURL = includeMusic
                ? project.musicFilename.map { clipsDirectory().appendingPathComponent($0) }
                : nil
            let result = try await CompositionService.buildComposition(
                from: clips,
                in: clipsDirectory(),
                musicURL: musicURL,
                orientation: project.outputOrientation,
                projectTimestampFormat: project.timestampFormat
            )
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".mov")
            let videoComposition = result.videoComposition.map {
                TimestampOverlay.exportComposition(
                    from: $0,
                    segments: result.timestampSegments,
                    position: project.timestampPosition
                )
            }
            try await ExportService.export(
                composition: result.composition,
                videoComposition: videoComposition,
                audioMix: result.audioMix,
                to: tmp,
                onProgress: { [self] p in exportProgress = p }
            )
            try await ExportService.saveToPhotoLibrary(url: tmp, creationDate: creationDate)
            try? FileManager.default.removeItem(at: tmp)
            showExportSuccess = true
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func initializeSortOrdersIfNeeded() {
        guard !project.clips.isEmpty,
              project.clips.allSatisfy({ $0.sortOrder == 0 }) else { return }
        let sorted = project.clips.sorted { $0.recordedAt < $1.recordedAt }
        for (i, clip) in sorted.enumerated() {
            clip.sortOrder = i
        }
        try? context.save()
    }

    @ViewBuilder
    private func clipRow(_ clip: Clip) -> some View {
        HStack {
            if let thumbnail = thumbnails[clip.id] {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 60, height: 40)
                    .clipped()
                    .cornerRadius(4)
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.gray.opacity(0.3))
                    .frame(width: 60, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(clip.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.subheadline)
                HStack(spacing: 4) {
                    Text(formattedDuration((clip.trimEnd > 0 ? clip.trimEnd : clip.duration) - clip.trimStart))
                    if clip.timestampSetting.resolved(projectFormat: project.timestampFormat) != nil {
                        Image(systemName: "clock")
                            .imageScale(.small)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if let range = clipRanges.first(where: { $0.id == clip.id }) {
                    player?.seek(to: range.start)
                    player?.play()
                    isPlaying = true
                }
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 32, height: 44)
            }
            .buttonStyle(.plain)
            Button {
                player?.pause()
                isPlaying = false
                clipToEdit = clip
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 36, height: 44)
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                duplicateClip(clip)
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            Button {
                Task { await saveClipToLibrary(clip) }
            } label: {
                Label("Save Clip to Library", systemImage: "square.and.arrow.down")
            }
            .disabled(isExporting)
        }
        .swipeActions(edge: .leading) {
            Button {
                Task { await saveClipToLibrary(clip) }
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .tint(.blue)
            .disabled(isExporting)
        }
        .id(clip.id)
        .listRowBackground(
            clip.id == currentClipID
                ? Color.white.opacity(0.12)
                : Color.black
        )
    }

    /// Inserts a copy of `clip` (same source file, same edits) right after it,
    /// so different parts of one recording can be used as separate clips.
    private func duplicateClip(_ clip: Clip) {
        for c in project.clips where c.sortOrder > clip.sortOrder {
            c.sortOrder += 1
        }
        let copy = Clip(
            filename: clip.filename,
            duration: clip.duration,
            sortOrder: clip.sortOrder + 1,
            recordedAt: clip.recordedAt
        )
        copy.trimStart = clip.trimStart
        copy.trimEnd = clip.trimEnd
        copy.rotationOverride = clip.rotationOverride
        copy.clipVolume = clip.clipVolume
        copy.musicVolume = clip.musicVolume
        copy.timestampSetting = clip.timestampSetting
        project.clips.append(copy)
        if let thumb = thumbnails[clip.id] {
            thumbnails[copy.id] = thumb
            thumbnailKeys[copy.id] = thumbnailKeys[clip.id]
        }
        try? context.save()
        scheduleRebuildPlayer()
    }

    private func reorderClips(from source: IndexSet, to destination: Int) {
        // Offsets are in the displayed (reversed) order.
        var clips = displayedClips
        clips.move(fromOffsets: source, toOffset: destination)
        for (index, clip) in clips.enumerated() {
            clip.sortOrder = clips.count - 1 - index
        }
        try? context.save()
        scheduleRebuildPlayer()
    }

    private func deleteClips(at offsets: IndexSet) {
        let dir = clipsDirectory()
        let toDelete = offsets.map { displayedClips[$0] }
        for clip in toDelete {
            project.clips.removeAll { $0.id == clip.id }
            let stillReferenced = project.clips.contains { $0.filename == clip.filename }
            if !stillReferenced {
                let url = dir.appendingPathComponent(clip.filename)
                ClipAssetCache.shared.remove(url)
                try? FileManager.default.removeItem(at: url)
            }
        }
        try? context.save()
        scheduleRebuildPlayer()
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    private var timestampMenu: some View {
        Menu {
            Picker("Timestamp", selection: Binding(
                get: { project.timestampFormat },
                set: { setTimestampFormat($0) }
            )) {
                Text("Off").tag(TimestampFormat?.none)
                ForEach(TimestampFormat.allCases) { f in
                    Text(f.label).tag(TimestampFormat?.some(f))
                }
            }
            Menu("Position") {
                Picker("Position", selection: Binding(
                    get: { project.timestampPosition },
                    set: { project.timestampPosition = $0; try? context.save() }
                )) {
                    ForEach(TimestampPosition.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }
            }
        } label: {
            Image(systemName: "clock")
                .font(.system(size: 20))
                .foregroundStyle(project.timestampFormat != nil ? .white : .white.opacity(0.6))
                .frame(width: 36, height: 44)
        }
        .disabled(isExporting)
    }

    private func setTimestampFormat(_ format: TimestampFormat?) {
        guard format != project.timestampFormat else { return }
        project.timestampFormat = format
        try? context.save()
        scheduleRebuildPlayer()
    }

    private func setOutputOrientation(_ orientation: OutputOrientation) {
        guard orientation != project.outputOrientation else { return }
        project.outputOrientation = orientation
        try? context.save()
        Task { await detectOrientationFromFirstClip() }
        scheduleRebuildPlayer()
    }

    private func detectOrientationFromFirstClip() async {
        switch project.outputOrientation {
        case .landscape: applyOrientation(landscape: true); return
        case .portrait: applyOrientation(landscape: false); return
        case .auto: break
        }
        guard let firstClip = sortedClips.first else { return }
        let url = clipsDirectory().appendingPathComponent(firstClip.filename)
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return }
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
        let size = CompositionService.finalDisplaySize(
            naturalSize: naturalSize, transform: transform, rotationOverride: firstClip.rotationOverride)
        applyOrientation(landscape: size.width > size.height)
    }

    private func applyOrientation(landscape: Bool) {
        AppDelegate.orientationMask = landscape ? [.portrait, .landscapeLeft, .landscapeRight] : .portrait
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        windowScene.windows.forEach { window in
            var vc: UIViewController? = window.rootViewController
            while let current = vc {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                vc = current.presentedViewController
            }
        }
        let orientations: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
    }
}

private extension UIImage {
    func rotated(by degrees: Int) -> UIImage {
        guard degrees != 0 else { return self }
        let radians = CGFloat(degrees) * .pi / 180
        let newSize = CGRect(origin: .zero, size: size)
            .applying(CGAffineTransform(rotationAngle: radians))
            .integral.size
        return UIGraphicsImageRenderer(size: newSize).image { ctx in
            ctx.cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            ctx.cgContext.rotate(by: radians)
            draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        }
    }
}
