import SwiftUI
import UniformTypeIdentifiers

// MARK: Model

struct FolderFile: Identifiable, Hashable {
    let id: String          // path relative to the folder
    let url: URL
    let name: String
    let size: Int
    let date: Date?
    var ext: String { (name as NSString).pathExtension.lowercased() }
}

struct AppFolder: Identifiable, Hashable {
    let id: String
    let name: String
    let bookmark: Data?     // nil = this app's own Documents
    var fileCount = 0
    var bytes = 0
}

/// Folders of other apps that the person picks in the Files picker (security-scoped bookmarks).
/// Only folders an app shares in Files can be picked; app caches stay closed to every app.
@MainActor
final class FolderStore: ObservableObject {
    @Published var folders: [AppFolder] = []
    @Published var busy = false
    let demo = ProcessInfo.processInfo.arguments.contains("-demo")
    private let key = "folders.bookmarks.v1"

    init() { load() }

    private func load() {
        if demo {
            folders = [AppFolder(id: "chrome", name: "Chrome", bookmark: nil, fileCount: 148, bytes: 2_410_000_000),
                       AppFolder(id: "documents", name: "Documents", bookmark: nil, fileCount: 63, bytes: 812_000_000),
                       AppFolder(id: "own", name: "Clean3000 Mail", bookmark: nil, fileCount: 41, bytes: 1_820_000_000)]
            return
        }
        let saved = UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
        var list: [AppFolder] = saved.compactMap { d in
            guard let id = d["id"] as? String, let name = d["name"] as? String, let bm = d["bookmark"] as? Data else { return nil }
            return AppFolder(id: id, name: name, bookmark: bm)
        }
        list.append(AppFolder(id: "own", name: "Clean3000 Mail", bookmark: nil))
        folders = list
    }

    private func persist() {
        let arr: [[String: Any]] = folders.compactMap { f in
            guard let bm = f.bookmark else { return nil }
            return ["id": f.id, "name": f.name, "bookmark": bm]
        }
        UserDefaults.standard.set(arr, forKey: key)
    }

    /// Returns the folder URL and whether security-scoped access was started (caller must stop it).
    func open(_ folder: AppFolder) -> (URL, Bool)? {
        guard let bm = folder.bookmark else {
            return (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0], false)
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bm, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        let ok = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
           let i = folders.firstIndex(where: { $0.id == folder.id }) {
            folders[i] = AppFolder(id: folder.id, name: folder.name, bookmark: fresh, fileCount: folder.fileCount, bytes: folder.bytes)
            persist()
        }
        return (url, ok)
    }

    func add(_ url: URL) -> String? {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let bm = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return "This folder cannot be kept. Pick a folder under On My iPhone."
        }
        let name = url.lastPathComponent
        folders.removeAll { $0.bookmark != nil && $0.name == name }
        folders.insert(AppFolder(id: UUID().uuidString, name: name, bookmark: bm), at: 0)
        persist()
        Task { await refreshSizes() }
        return nil
    }

    func remove(_ folder: AppFolder) {
        guard folder.bookmark != nil else { return }
        folders.removeAll { $0.id == folder.id }
        persist()
    }

    nonisolated static func list(_ root: URL, limit: Int = 30_000) -> [FolderFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [FolderFile] = []
        let base = root.standardizedFileURL.path
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let size = v.totalFileAllocatedSize ?? v.fileSize ?? 0
            var rel = u.standardizedFileURL.path
            if rel.hasPrefix(base) { rel = String(rel.dropFirst(base.count)) }
            out.append(FolderFile(id: rel, url: u, name: u.lastPathComponent, size: size, date: v.contentModificationDate))
            if out.count >= limit { break }
        }
        return out.sorted { $0.size > $1.size }
    }

    func refreshSizes() async {
        if demo { return }
        for f in folders {
            guard case let (url, scoped)? = open(f) else { continue }
            let files = await Task.detached { FolderStore.list(url) }.value
            if scoped { url.stopAccessingSecurityScopedResource() }
            if let i = folders.firstIndex(where: { $0.id == f.id }) {
                folders[i].fileCount = files.count
                folders[i].bytes = files.reduce(0) { $0 + $1.size }
            }
        }
    }

    static func demoFiles() -> [FolderFile] {
        let d = { (days: Double) in Date().addingTimeInterval(-days * 86_400) }
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
        let items: [(String, Int, Double)] = [
            ("Backstage-FW27-final.mov", 812_000_000, 54), ("home-like-home-installation.zip", 344_000_000, 7),
            ("WeTransfer-Conforma-02.zip", 198_000_000, 32), ("COEVAL-Issue4-print.pdf", 96_000_000, 45),
            ("video-hoka-marni.mp4", 71_000_000, 21), ("Moodboard-Estabel.pdf", 38_000_000, 12),
            ("Tuttaunanotte 2_programma.pdf", 1_200_000, 27), ("Keep-this-character-exact.png", 1_100_000, 6),
            ("Incarico 2753_OCCC_2.pdf", 778_000, 16), ("Sent_by_Docusign_Final.pdf", 303_000, 25),
            ("Biglietto treno Milano - Lugano.pdf", 197_000, 25), ("Donald Gjoka Zug Hall.pdf", 135_000, 2),
        ]
        return items.map { FolderFile(id: $0.0, url: base.appendingPathComponent($0.0), name: $0.0, size: $0.1, date: d($0.2)) }
    }
}

// MARK: Folder list

struct AppFoldersView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var folders: FolderStore
    @State private var picking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("App folders").font(.system(size: 30, weight: .heavy))
                Text("Folders you added · \(folders.folders.count)").font(.system(size: 14)).foregroundColor(Theme.dim)

                VStack(spacing: 0) {
                    ForEach(Array(folders.folders.enumerated()), id: \.element.id) { i, f in
                        NavigationLink(value: "folder:" + f.id) {
                            HStack(spacing: 12) {
                                Text(String(f.name.prefix(3)).uppercased()).font(.system(size: 11, weight: .heavy))
                                    .foregroundColor(Theme.dim).frame(width: 40, height: 40)
                                    .background(RoundedRectangle(cornerRadius: 9).fill(Theme.button))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(f.name).font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text).lineLimit(1)
                                    Text(f.bookmark == nil && !folders.demo ? "Saved attachments" : "\(f.fileCount) files")
                                        .font(.system(size: 12)).foregroundColor(Theme.dim)
                                }
                                Spacer()
                                Text(formatSize(f.bytes)).font(.system(size: 15, weight: .bold)).monospacedDigit()
                                    .foregroundColor(i == 0 ? Theme.accent : Theme.text)
                                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundColor(Color(hex: 0x55555D))
                            }
                            .padding(.vertical, 12)
                            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1).opacity(i == 0 ? 0 : 1) }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if f.bookmark != nil {
                                Button("Remove from list", role: .destructive) { folders.remove(f) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))

                PillButton(title: "+ Add a folder", style: .primary) { picking = true }

                Text("Tap Add a folder, choose On My iPhone and select the app folder (Chrome, Documents...). Clean3000 remembers it and lists every file by size. Long-press a folder to remove it from the list.\n\nOnly folders an app shares in Files can be added. Browser cache stays closed to every app: clear it from Chrome, see Guided cleanup.")
                    .font(.system(size: 13)).foregroundColor(Theme.dim).fixedSize(horizontal: false, vertical: true)
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
            }
            .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task { await folders.refreshSizes() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                if let err = folders.add(url) { model.show(err, error: true) } else { model.show("\(url.lastPathComponent) added.") }
            case .failure(let e):
                model.show(e.localizedDescription, error: true)
            }
        }
    }
}

// MARK: Files of one folder

struct FolderFilesView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var folders: FolderStore
    let folderID: String
    @State private var files: [FolderFile] = []
    @State private var loading = true
    @State private var selected: Set<String> = []
    @State private var filter = "All"
    @State private var oldest = false
    @State private var confirm = false
    @State private var scopedURL: URL?

    private var folder: AppFolder? { folders.folders.first { $0.id == folderID } }

    private func kind(_ f: FolderFile) -> String {
        if let t = UTType(filenameExtension: f.ext) {
            if t.conforms(to: .movie) || t.conforms(to: .video) { return "Video" }
            if t.conforms(to: .pdf) { return "PDF" }
            if t.conforms(to: .image) { return "Images" }
            if t.conforms(to: .archive) || ["zip", "rar", "7z"].contains(f.ext) { return "Archives" }
        }
        return "Other"
    }

    var body: some View {
        let shown = files.filter { f in
            switch filter {
            case "> 10 MB": return f.size >= 10_000_000
            case "> 100 MB": return f.size >= 100_000_000
            case "All": return true
            default: return kind(f) == filter
            }
        }
        .sorted { oldest ? ($0.date ?? .distantPast) < ($1.date ?? .distantPast) : $0.size > $1.size }
        let sel = files.filter { selected.contains($0.id) }
        let selBytes = sel.reduce(0) { $0 + $1.size }

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(folder?.name ?? "Folder").font(.system(size: 30, weight: .heavy))
                Text("\(files.count) files · \(formatSize(files.reduce(0) { $0 + $1.size }))" + (sel.isEmpty ? "" : " · \(sel.count) selected · \(formatSize(selBytes))"))
                    .font(.system(size: 14)).foregroundColor(Theme.dim)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(["All", "> 10 MB", "> 100 MB", "PDF", "Video", "Images", "Archives"], id: \.self) { c in
                            Chip(title: c, on: filter == c) { filter = c }
                        }
                        Chip(title: oldest ? "Oldest first" : "Biggest first", on: oldest) { oldest.toggle() }
                    }
                }
                if loading {
                    ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 30)
                } else if shown.isEmpty {
                    Text(files.isEmpty ? "This folder is empty, or iOS did not give access. Remove it and add it again." : "No file matches this filter.")
                        .font(.system(size: 14)).foregroundColor(Theme.dim).padding(.top, 20)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { i, f in
                            let on = selected.contains(f.id)
                            Button {
                                if on { selected.remove(f.id) } else { selected.insert(f.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Text(f.ext.isEmpty ? "FILE" : String(f.ext.prefix(4)).uppercased())
                                        .font(.system(size: 10.5, weight: .heavy)).foregroundColor(Theme.dim)
                                        .frame(width: 40, height: 40)
                                        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.button))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(f.name).font(.system(size: 14.5, weight: .semibold)).foregroundColor(Theme.text)
                                            .lineLimit(1).truncationMode(.middle)
                                        Text(f.date?.formatted(.dateTime.day().month(.abbreviated).year()) ?? "")
                                            .font(.system(size: 12)).foregroundColor(Theme.dim)
                                    }
                                    Spacer(minLength: 6)
                                    Text(formatSize(f.size)).font(.system(size: 14.5, weight: .bold)).monospacedDigit()
                                        .foregroundColor(f.size >= 100_000_000 ? Theme.accent : Theme.text)
                                    CheckDot(on: on)
                                }
                                .padding(.vertical, 10)
                                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1).opacity(i == 0 ? 0 : 1) }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
                }
                Color.clear.frame(height: 90)
            }
            .padding(.horizontal, 18).padding(.top, 4)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                if sel.isEmpty || folders.demo {
                    PillButton(title: "Open / Share", disabled: true) {}
                } else {
                    ShareLink(items: sel.map(\.url)) {
                        Text("Open / Share").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Theme.button))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
                    }
                }
                PillButton(title: sel.isEmpty ? "Delete" : "Delete \(sel.count) · \(formatSize(selBytes))", style: .danger, disabled: sel.isEmpty) {
                    confirm = true
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Theme.panel.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
        .confirmationDialog("Delete \(sel.count) files (\(formatSize(selBytes)))?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { delete(sel) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They are deleted from \(folder?.name ?? "the folder") for good. This cannot be undone.")
        }
        .task { await load() }
        .onDisappear {
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if folders.demo {
            files = FolderStore.demoFiles()
            selected = Set(files.prefix(3).map(\.id))
            return
        }
        guard let f = folder, case let (url, scoped)? = folders.open(f) else {
            model.show("iOS did not give access to this folder. Remove it and add it again.", error: true)
            return
        }
        if scoped { scopedURL = url }
        files = await Task.detached { FolderStore.list(url) }.value
    }

    private func delete(_ list: [FolderFile]) {
        var freed = 0, failed = 0
        var gone: Set<String> = []
        for f in list {
            if folders.demo { freed += f.size; gone.insert(f.id); continue }
            do {
                try FileManager.default.removeItem(at: f.url)
                freed += f.size
                gone.insert(f.id)
            } catch { failed += 1 }
        }
        files.removeAll { gone.contains($0.id) }
        selected.subtract(gone)
        if let i = folders.folders.firstIndex(where: { $0.id == folderID }) {
            folders.folders[i].fileCount = files.count
            folders.folders[i].bytes = files.reduce(0) { $0 + $1.size }
        }
        model.show(failed == 0 ? "\(formatSize(freed)) deleted." : "\(formatSize(freed)) deleted, \(failed) files could not be deleted.", error: failed > 0)
    }
}
