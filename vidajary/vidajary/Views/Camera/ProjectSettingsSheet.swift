import SwiftUI
import SwiftData
import LinkPresentation

struct ProjectSettingsSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    var project: Project
    var onDeleted: (() -> Void)?

    @State private var name = ""
    @State private var showDeleteConfirm = false

    @State private var isExporting = false
    @State private var archiveURL: URL?
    @State private var exportError: String?
    @State private var exportResult: ExportResult? = nil

    enum ExportResult: Equatable { case success, failure(String) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Project Name") {
                    TextField("Name", text: $name)
                }
                Section {
                    Toggle("Save clips to Photos", isOn: Bindable(project).saveClipsToLibrary)
                }
                Section {
                    Picker("Output Orientation", selection: Bindable(project).outputOrientation) {
                        ForEach(OutputOrientation.allCases) { o in
                            Text(o.label).tag(o)
                        }
                    }
                } footer: {
                    Text("Auto uses the orientation of the first clip. Clips that don't match are fitted with black bars.")
                }
                Section {
                    Picker("Timestamp", selection: Bindable(project).timestampFormat) {
                        Text("Off").tag(TimestampFormat?.none)
                        ForEach(TimestampFormat.allCases) { f in
                            Text(f.label).tag(TimestampFormat?.some(f))
                        }
                    }
                    if project.timestampFormat != nil || project.clips.contains(where: { $0.timestampSetting != .project }) {
                        Picker("Position", selection: Bindable(project).timestampPosition) {
                            ForEach(TimestampPosition.allCases) { p in
                                Text(p.label).tag(p)
                            }
                        }
                    }
                } footer: {
                    Text("Burns the recording time into the exported video. Individual clips can override this in Edit Clip.")
                }

                Section("Archive") {
                    if isExporting {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Creating archive…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Export Archive") {
                            startExport()
                        }
                    }
                }

                Section {
                    Button("Delete Project", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if !name.isEmpty { project.name = name }
                        try? context.save()
                        dismiss()
                    }
                }
            }
            .onAppear { name = project.name }
            .confirmationDialog(
                "Delete \"\(project.name)\"?",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete Project", role: .destructive) {
                    deleteProject()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("All clips will be permanently deleted. Export an archive first if you want to preserve this project.")
            }
            .alert("Export Failed", isPresented: .init(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("OK") { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
            .alert(
                exportResult == .success ? "Exported Successfully" : "Export Failed",
                isPresented: .init(get: { exportResult != nil }, set: { if !$0 { exportResult = nil } })
            ) {
                Button("OK") { exportResult = nil }
            } message: {
                if case .failure(let msg) = exportResult {
                    Text(msg)
                } else {
                    Text("The archive was saved successfully.")
                }
            }
        }
    }

    private func startExport() {
        isExporting = true
        // Keep the screen awake so auto-lock can't suspend the share-sheet upload (e.g. to Google Drive).
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            let safeName = project.name
                .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
                .joined(separator: "-")
            let filename = safeName.isEmpty ? "archive" : safeName
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(filename).zip")
            do {
                try ArchiveService.export(project: project, to: tempURL)
                archiveURL = tempURL
                isExporting = false
                presentArchiveShareSheet(for: tempURL)
            } catch {
                // Don't leave a partly written archive taking up space.
                try? FileManager.default.removeItem(at: tempURL)
                isExporting = false
                UIApplication.shared.isIdleTimerDisabled = false
                exportError = error.localizedDescription
            }
        }
    }

    /// Presents the system share sheet for the finished archive. It's presented
    /// directly with UIKit rather than wrapped in a SwiftUI sheet, and is given the
    /// archive's name and icon up front: otherwise it inspects the file to build its
    /// preview, which for a multi-GB archive leaves a black screen for a long time.
    private func presentArchiveShareSheet(for url: URL) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard var top = scene?.keyWindow?.rootViewController else {
            finishSharing(url: url, completed: false, error: nil)
            return
        }
        while let presented = top.presentedViewController { top = presented }

        let vc = UIActivityViewController(activityItems: [ArchiveShareItem(url: url)], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        vc.completionWithItemsHandler = { _, completed, _, error in
            finishSharing(url: url, completed: completed, error: error)
        }
        top.present(vc, animated: true)
    }

    private func finishSharing(url: URL, completed: Bool, error: Error?) {
        UIApplication.shared.isIdleTimerDisabled = false
        // The archive is a full copy of the project; free the space right away.
        try? FileManager.default.removeItem(at: url)
        archiveURL = nil
        if let error {
            exportResult = .failure(error.localizedDescription)
        } else if completed {
            exportResult = .success
        }
        // cancelled (completed == false, error == nil): no feedback
    }

    private func deleteProject() {
        let dir = clipsDirectory()
        for clip in project.clips {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(clip.filename))
        }
        if let music = project.musicFilename {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(music))
        }
        context.delete(project)
        try? context.save()
        dismiss()
        onDeleted?()
    }
}

// MARK: - Share sheet wrapper

/// Share-sheet item for the archive file. Supplying the preview metadata here
/// stops the share sheet from reading the (possibly huge) file to build one.
private final class ArchiveShareItem: NSObject, UIActivityItemSource {
    let url: URL
    init(url: URL) { self.url = url }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        url
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = url.lastPathComponent
        if let icon = UIImage(systemName: "doc.zipper") {
            metadata.iconProvider = NSItemProvider(object: icon)
        }
        return metadata
    }
}
