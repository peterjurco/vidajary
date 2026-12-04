import SwiftUI
import SwiftData

struct ContentView: View {
    @Query private var projects: [Project]
    @AppStorage("lastActiveProjectID") private var lastActiveProjectID: String = ""
    @State private var activeProject: Project?
    @State private var showProjects = false

    var body: some View {
        Group {
            if let project = activeProject {
                CameraView(project: project, onShowProjects: {
                    showProjects = true
                }, onProjectDeleted: {
                    activeProject = nil
                })
                .fullScreenCover(isPresented: $showProjects) {
                    ProjectsView(activeProject: $activeProject)
                }
            } else {
                ProjectsView(activeProject: $activeProject)
            }
        }
        .onChange(of: activeProject) { _, newProject in 
            lastActiveProjectID = newProject?.id.uuidString ?? ""
            if newProject != nil {
                showProjects = false
            }
        }
        .onAppear {
            if activeProject == nil, !lastActiveProjectID.isEmpty {
                activeProject = projects.first { $0.id.uuidString == lastActiveProjectID }
            }
            #if DEBUG
            printLeftoverFiles()
            #endif
        }
    }

    #if DEBUG
    /// Prints which stored files no project uses to the Xcode console. Deletes nothing.
    private func printLeftoverFiles() {
        let projectFiles = projects.map { project in
            var files = Set(project.clips.map(\.filename))
            if let music = project.musicFilename { files.insert(music) }
            return (name: project.name, files: files)
        }
        let report = StorageReport.make(
            projectFiles: projectFiles,
            clipsDirectory: clipsDirectory(),
            tempDirectory: FileManager.default.temporaryDirectory
        )
        print(report.text)
    }
    #endif
}
