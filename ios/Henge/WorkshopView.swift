import SwiftUI
import Foundation
import UIKit

private struct WorkshopRequest: Codable {
    let project: String
    let prompt: String
    let requireIPA: Bool
}

private struct WorkshopStatus: Codable {
    let state: String
    let message: String
    let artifact: String?
}

private struct WorkshopJob: Identifiable {
    let folder: URL
    let request: WorkshopRequest
    let status: WorkshopStatus?
    var id: String { folder.lastPathComponent }
}

struct WorkshopView: View {
    @State private var project = "MyApp"
    @State private var prompt = ""
    @State private var requireIPA = true
    @State private var jobs: [WorkshopJob] = []
    @State private var error: String?
    private var root: URL { Sharing.folder.appendingPathComponent("Workshop", isDirectory: true) }
    private let command = "python3 ~/Henge/Workshop/workshop.py"

    var body: some View {
        List {
            Section("On-device development") {
                Text("OpenCode Go · DeepSeek V4.1 Flash")
                    .font(.headline)
                Text("The agent and compilers run inside your Henge Mac on this device. Only AI inference uses the network.")
                    .font(.footnote)
                Button("Prepare guest worker") {
                    do { try prepare(); error = nil } catch { self.error = error.localizedDescription }
                }
                Text("Start your Mac, set up Henge sharing, and install Python 3 and the required compiler/SDK. Run this in guest Terminal and enter your Go API key there.")
                    .font(.footnote)
                Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy start command") { UIPasteboard.general.string = command }
                Text("The key is entered only in the guest terminal and is not stored by the workshop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("New task") {
                TextField("Project name", text: $project)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextEditor(text: $prompt).frame(minHeight: 110)
                Toggle("Require IPA", isOn: $requireIPA)
                Button("Queue on-device task") { submit() }
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error { Section("Error") { Text(error).foregroundStyle(.red) } }
            Section("Tasks") {
                if jobs.isEmpty { Text("No tasks yet").foregroundStyle(.secondary) }
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.request.project).font(.headline)
                        Text(job.status?.state.capitalized ?? "Queued").font(.subheadline)
                        Text(job.request.prompt).font(.caption).lineLimit(3)
                        if let status = job.status {
                            Text(status.message).font(.caption).textSelection(.enabled)
                            if status.state == "complete", status.artifact == "Application.ipa" {
                                let ipa = job.folder.appendingPathComponent("Application.ipa")
                                if FileManager.default.fileExists(atPath: ipa.path) {
                                    ShareLink(item: ipa) { Label("Share IPA", systemImage: "square.and.arrow.up") }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Workshop")
        .task {
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
        }
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let source = Bundle.main.url(forResource: "workshop", withExtension: "py") else {
            throw NSError(domain: "Workshop", code: 1, userInfo: [NSLocalizedDescriptionKey: "Guest worker missing from app bundle"])
        }
        try Data(contentsOf: source).write(to: root.appendingPathComponent("workshop.py"), options: .atomic)
    }

    private func submit() {
        do {
            guard project.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$", options: .regularExpression) != nil else {
                throw NSError(domain: "Workshop", code: 2, userInfo: [NSLocalizedDescriptionKey: "Use 1–64 letters, numbers, hyphens or underscores; start with a letter or number."])
            }
            try prepare()
            let folder = root.appendingPathComponent("job-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let request = WorkshopRequest(project: project, prompt: prompt, requireIPA: requireIPA)
            try JSONEncoder().encode(request).write(to: folder.appendingPathComponent("request.json"), options: .atomic)
            prompt = ""
            error = nil
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        jobs = folders.filter { $0.lastPathComponent.hasPrefix("job-") }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            return a > b
        }.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("request.json")),
                  let request = try? JSONDecoder().decode(WorkshopRequest.self, from: data) else { return nil }
            let status = (try? Data(contentsOf: folder.appendingPathComponent("status.json"))).flatMap { try? JSONDecoder().decode(WorkshopStatus.self, from: $0) }
            return WorkshopJob(folder: folder, request: request, status: status)
        }
    }
}
