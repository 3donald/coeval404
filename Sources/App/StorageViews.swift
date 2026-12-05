import SwiftUI
import Photos

// MARK: Thumbnails

struct Thumb: View {
    let item: MediaItem
    var demo: Bool
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if demo {
                    LinearGradient(colors: [Color(hue: item.demoHue, saturation: 0.35, brightness: 0.42),
                                            Color(hue: item.demoHue, saturation: 0.4, brightness: 0.16)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                } else {
                    Theme.button
                }
            }
        }
        .task(id: item.id) {
            guard !demo, image == nil else { return }
            image = await Self.load(item.id)
        }
    }

    static func load(_ id: String) async -> UIImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 260, height: 260),
                                                  contentMode: .aspectFill, options: opts) { img, _ in
                cont.resume(returning: img)
            }
        }
    }
}

struct CheckDot: View {
    let on: Bool
    var body: some View {
        ZStack {
            Circle().fill(on ? Theme.accent : Color.black.opacity(0.25))
            Circle().stroke(on ? Theme.accent : .white, lineWidth: 2)
            if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .black)).foregroundColor(.black) }
        }
        .frame(width: 22, height: 22)
    }
}

struct Tag: View {
    let text: String
    var color: Color = Color.black.opacity(0.6)
    var fg: Color = .white
    var body: some View {
        Text(text).font(.system(size: 10.5, weight: .heavy)).monospacedDigit()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundColor(fg)
            .background(Capsule().fill(color))
    }
}

func durationText(_ s: Double) -> String {
    let t = Int(s.rounded())
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
}

// MARK: Overview

struct StorageView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var store: StorageModel
    @EnvironmentObject var folders: FolderStore
    @State private var path: [String] = {
        guard let s = UserDefaults.standard.string(forKey: "screen") else { return [] }
        return s.hasPrefix("folder:") ? ["folders", s] : [s]
    }()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Storage").font(.system(size: 32, weight: .heavy))
                        Text(UIDevice.current.name + " · " + formatSize(store.totalBytes))
                            .font(.system(size: 14)).foregroundColor(Theme.dim)
                    }
                    .padding(.top, 14)

                    usageCard

                    if store.authorized == .denied || store.authorized == .restricted {
                        notice("Clean3000 Mail has no access to Photos. Allow it in Settings > Privacy and Security > Photos > Clean3000 Mail > Full Access.",
                               button: "Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    } else if !store.scanned {
                        notice("Scan the photo library to find heavy videos, duplicates and screenshots. Nothing is deleted without your confirmation.",
                               button: "Scan iPhone") { Task { await store.scan() } }
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("You can free up").font(.system(size: 13)).foregroundColor(Theme.dim)
                            HStack(alignment: .firstTextBaseline) {
                                Text(formatSize(store.freeable)).font(.system(size: 30, weight: .bold)).foregroundColor(Theme.accent)
                                Spacer()
                                Button { Task { await store.scan() } } label: {
                                    Label("Rescan", systemImage: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 7)
                                        .background(Capsule().fill(Theme.button)).overlay(Capsule().stroke(Theme.line))
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.accent.opacity(0.35)))
                    }

                    VStack(spacing: 0) {
                        NavigationLink(value: "videos") {
                            row("film", "Large videos", "\(store.bigVideos.count) videos over 100 MB", store.bigVideosBytes, accent: true)
                        }
                        NavigationLink(value: "duplicates") {
                            row("square.on.square", "Duplicates and bursts", "\(store.dupCount) extra photos", store.dupBytes)
                        }
                        NavigationLink(value: "shots") {
                            row("camera.viewfinder", "Screenshots", "\(store.screenshots.count) screenshots", store.shotsBytes)
                        }
                        NavigationLink(value: "folders") {
                            row("folder", "App folders", "Chrome downloads and other app files", folders.folders.reduce(0) { $0 + $1.bytes }, trailing: nil)
                        }
                        NavigationLink(value: "files") {
                            row("paperclip", "Clean3000 Mail files", "Saved attachments and temporary files", store.appBytes)
                        }
                        NavigationLink(value: "guide") {
                            row("checklist", "Guided cleanup", "Messages, WhatsApp, Chrome, Safari, apps", nil, trailing: "7 steps")
                        }
                    }
                    .padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
                    .disabled(store.scanning != nil)

                    Text("Sizes are those of the original files. With iCloud Photos and Optimise iPhone Storage on, the iPhone may keep smaller copies, so the space freed on the phone can be less.")
                        .font(.system(size: 12)).foregroundColor(Theme.dim).padding(.top, 2)
                }
                .padding(.horizontal, 22).padding(.bottom, 30)
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .overlay {
                if let s = store.scanning {
                    ZStack {
                        Color.black.opacity(0.55).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView(value: store.progress).tint(Theme.accent).frame(width: 200)
                            Text(s).font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center)
                            Text("Keep the app open").font(.system(size: 12)).foregroundColor(Theme.dim)
                        }
                        .padding(28).frame(maxWidth: 300)
                        .background(RoundedRectangle(cornerRadius: 20).fill(Theme.panel))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Theme.line))
                    }
                }
            }
            .onAppear { store.readDisk(); store.readAppFiles() }
            .navigationDestination(for: String.self) { screen in
                switch screen {
                case "videos": VideosView()
                case "duplicates": DuplicatesView()
                case "shots": ShotsView()
                case "files": AppFilesView()
                case "folders": AppFoldersView()
                case let f where f.hasPrefix("folder:"): FolderFilesView(folderID: String(f.dropFirst(7)))
                default: GuideView()
                }
            }
        }
        .tint(Theme.accent)
    }

    private var usageCard: some View {
        let total = max(store.totalBytes, 1)
        let other = max(0, store.usedBytes - store.photosBytes - store.videosBytes)
        let parts: [(String, Int, Color)] = store.scanned
            ? [("Photos", store.photosBytes, Color(hex: 0x4D8DFF)), ("Videos", store.videosBytes, Theme.accent), ("Apps and system", other, Theme.dim)]
            : [("Used", store.usedBytes, Theme.dim)]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(formatSize(store.usedBytes)).font(.system(size: 30, weight: .bold))
                Text("used · \(formatSize(store.freeBytes)) free").font(.system(size: 15)).foregroundColor(Theme.dim)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(parts, id: \.0) { p in
                        Rectangle().fill(p.2).frame(width: geo.size.width * min(1, Double(p.1) / Double(total)))
                    }
                    Spacer(minLength: 0)
                }
                .background(Theme.line)
                .clipShape(Capsule())
            }
            .frame(height: 14)
            HStack(spacing: 14) {
                ForEach(parts, id: \.0) { p in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3).fill(p.2).frame(width: 9, height: 9)
                        Text("\(p.0) \(formatSize(p.1))").font(.system(size: 12)).foregroundColor(Theme.dim).lineLimit(1)
                    }
                }
            }
            .minimumScaleFactor(0.8)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
    }

    private func notice(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text).font(.system(size: 14)).foregroundColor(Theme.dim).fixedSize(horizontal: false, vertical: true)
            PillButton(title: button, style: .primary, action: action)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
    }

    private func row(_ icon: String, _ title: String, _ sub: String, _ bytes: Int?, accent: Bool = false, trailing: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 17)).frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 11).fill(Theme.button))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Text(store.scanned || bytes == nil || title.hasPrefix("Clean3000") || title == "App folders" ? sub : "Scan first")
                    .font(.system(size: 12)).foregroundColor(Theme.dim).lineLimit(1)
            }
            Spacer(minLength: 6)
            if let trailing {
                Text(trailing).font(.system(size: 14, weight: .bold)).foregroundColor(Theme.dim)
            } else if let bytes, store.scanned || title.hasPrefix("Clean3000") || title == "App folders" {
                Text(formatSize(bytes)).font(.system(size: 15, weight: .bold)).monospacedDigit()
                    .foregroundColor(accent ? Theme.accent : Theme.text)
            }
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundColor(Color(hex: 0x55555D))
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1).opacity(icon == "film" ? 0 : 1) }
        .contentShape(Rectangle())
    }
}

// MARK: Shared grid screen with delete bar

struct MediaGridScreen<Header: View>: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var store: StorageModel
    let title: String
    let items: [MediaItem]
    let showDuration: Bool
    @ViewBuilder let header: () -> Header
    @Binding var selected: Set<String>
    @State private var confirm = false

    var body: some View {
        let sel = items.filter { selected.contains($0.id) }
        let selBytes = sel.reduce(0) { $0 + $1.size }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.system(size: 30, weight: .heavy))
                Text("\(items.count) items · \(formatSize(items.reduce(0) { $0 + $1.size }))" + (sel.isEmpty ? "" : " · \(sel.count) selected"))
                    .font(.system(size: 14)).foregroundColor(Theme.dim)
                header()
                if items.isEmpty {
                    Text("Nothing here.").font(.system(size: 14)).foregroundColor(Theme.dim).padding(.top, 20)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(items) { item in
                        let on = selected.contains(item.id)
                        Button {
                            if on { selected.remove(item.id) } else { selected.insert(item.id) }
                        } label: {
                            Thumb(item: item, demo: store.demo)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(alignment: .topTrailing) { Tag(text: formatSize(item.size)).padding(5) }
                                .overlay(alignment: .bottomLeading) {
                                    if showDuration && item.duration > 0 {
                                        Text(durationText(item.duration)).font(.system(size: 11, weight: .bold))
                                            .shadow(color: .black, radius: 2).padding(6)
                                    }
                                }
                                .overlay(alignment: .bottomTrailing) { CheckDot(on: on).padding(6) }
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Theme.accent : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Color.clear.frame(height: 90)
            }
            .padding(.horizontal, 18).padding(.top, 4)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                PillButton(title: sel.count == items.count && !items.isEmpty ? "Select none" : "Select all", disabled: items.isEmpty) {
                    selected = sel.count == items.count ? [] : Set(items.map(\.id))
                }
                PillButton(title: sel.isEmpty ? "Delete" : "Delete \(sel.count) · \(formatSize(selBytes))", style: .danger, disabled: sel.isEmpty) {
                    confirm = true
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Theme.panel.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
        .confirmationDialog("Delete \(sel.count) items (\(formatSize(selBytes)))?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let ids = Set(sel.map(\.id))
                Task {
                    if await store.delete(ids) {
                        selected.subtract(ids)
                        model.show("Moved to Recently Deleted. To free the space now: Photos > Albums > Recently Deleted > Delete All.")
                    } else {
                        model.show("Nothing deleted.", error: true)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They go to Recently Deleted in Photos and can be restored for 30 days. With iCloud Photos on, they are also removed from your other devices.")
        }
    }
}

struct Chip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: on ? .bold : .medium))
                .padding(.horizontal, 13).padding(.vertical, 8)
                .foregroundColor(on ? .black : Theme.text)
                .background(Capsule().fill(on ? Theme.accent : Theme.button))
        }
        .buttonStyle(.plain)
    }
}

struct VideosView: View {
    @EnvironmentObject var store: StorageModel
    @State private var minMB = 100
    @State private var oldest = false
    @State private var selected: Set<String> = []

    var body: some View {
        let list = store.videos.filter { $0.size >= minMB * 1_000_000 }
            .sorted { oldest ? ($0.date ?? .distantPast) < ($1.date ?? .distantPast) : $0.size > $1.size }
        MediaGridScreen(title: "Large videos", items: list, showDuration: true, header: {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Chip(title: "> 100 MB", on: minMB == 100) { minMB = 100 }
                    Chip(title: "> 500 MB", on: minMB == 500) { minMB = 500 }
                    Chip(title: "> 1 GB", on: minMB == 1000) { minMB = 1000 }
                    Chip(title: oldest ? "Oldest first" : "Biggest first", on: oldest) { oldest.toggle() }
                }
            }
            .padding(.bottom, 4)
        }, selected: $selected)
    }
}

struct ShotsView: View {
    @EnvironmentObject var store: StorageModel
    @State private var selected: Set<String> = []

    var body: some View {
        MediaGridScreen(title: "Screenshots", items: store.screenshots, showDuration: false, header: { EmptyView() }, selected: $selected)
    }
}

// MARK: Duplicates

struct DuplicatesView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var store: StorageModel
    @State private var deselected: Set<String> = []
    @State private var confirm = false

    var body: some View {
        let chosen = store.groups.flatMap(\.extras).filter { !deselected.contains($0.id) }
        let bytes = chosen.reduce(0) { $0 + $1.size }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Duplicates").font(.system(size: 30, weight: .heavy))
                Text("Best shot kept automatically · \(store.groups.count) groups")
                    .font(.system(size: 14)).foregroundColor(Theme.dim)
                if store.groups.isEmpty {
                    Text("No duplicates or bursts found.").font(.system(size: 14)).foregroundColor(Theme.dim).padding(.top, 20)
                }
                ForEach(store.groups) { g in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text([g.date.map { $0.formatted(.dateTime.day().month(.abbreviated).year()) } ?? "",
                                  g.isBurst ? "Burst" : "", "\(g.extras.count + 1) photos"].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 13)).foregroundColor(Theme.dim)
                            Spacer()
                            Text("free " + formatSize(g.extras.filter { !deselected.contains($0.id) }.reduce(0) { $0 + $1.size }))
                                .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Thumb(item: g.keep, demo: store.demo).frame(width: 92, height: 92)
                                    .overlay(alignment: .topLeading) { Tag(text: "KEEP", color: Theme.ok, fg: .black).padding(5) }
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                ForEach(g.extras) { e in
                                    let on = !deselected.contains(e.id)
                                    Button {
                                        if on { deselected.insert(e.id) } else { deselected.remove(e.id) }
                                    } label: {
                                        Thumb(item: e, demo: store.demo).frame(width: 92, height: 92)
                                            .overlay(alignment: .bottomTrailing) { CheckDot(on: on).padding(6) }
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Theme.accent : .clear, lineWidth: 2))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                Text("Tap a photo to keep it too. Deleted photos go to Recently Deleted and can be restored for 30 days.")
                    .font(.system(size: 12)).foregroundColor(Theme.dim)
                Color.clear.frame(height: 80)
            }
            .padding(.horizontal, 18).padding(.top, 4)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            PillButton(title: chosen.isEmpty ? "Delete" : "Delete \(chosen.count) · \(formatSize(bytes))", style: .danger, disabled: chosen.isEmpty) {
                confirm = true
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Theme.panel.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
        .confirmationDialog("Delete \(chosen.count) photos (\(formatSize(bytes)))?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let ids = Set(chosen.map(\.id))
                Task {
                    if await store.delete(ids) {
                        model.show("Moved to Recently Deleted. To free the space now: Photos > Albums > Recently Deleted > Delete All.")
                    } else {
                        model.show("Nothing deleted.", error: true)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The photo marked KEEP in each group stays. The others go to Recently Deleted for 30 days.")
        }
    }
}

// MARK: App files

struct AppFilesView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var store: StorageModel
    @State private var confirmSaved = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Clean3000 Mail files").font(.system(size: 30, weight: .heavy))
                card("Temporary files", "Downloads and caches the app no longer needs. Safe to clear.", store.tempBytes, "Clear", danger: false) {
                    let n = store.clearTemp()
                    model.show("\(formatSize(n)) cleared.")
                }
                card("Saved attachments", "The files saved from your emails, in Files > On My iPhone > Clean3000 Mail. Move the ones you need first.",
                     store.savedBytes, "Delete all", danger: true) { confirmSaved = true }
            }
            .padding(.horizontal, 18).padding(.top, 4)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.readAppFiles() }
        .confirmationDialog("Delete all saved attachments (\(formatSize(store.savedBytes)))?", isPresented: $confirmSaved, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) {
                let n = store.deleteSaved()
                model.show("\(formatSize(n)) deleted.")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone. The emails on the server are not touched.")
        }
    }

    private func card(_ title: String, _ text: String, _ bytes: Int, _ button: String, danger: Bool, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 16, weight: .bold))
                Spacer()
                Text(formatSize(bytes)).font(.system(size: 16, weight: .bold)).monospacedDigit()
            }
            Text(text).font(.system(size: 13)).foregroundColor(Theme.dim).fixedSize(horizontal: false, vertical: true)
            PillButton(title: button, style: danger ? .danger : .plain, disabled: bytes == 0, action: action)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
    }
}

// MARK: Guided cleanup

struct GuideView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("guide.done") private var doneRaw = ""

    /// Opens Chrome (googlechrome:// needs no permission to open). If Chrome is missing, says so.
    private func openChrome() {
        guard let url = URL(string: "googlechrome://") else { return }
        UIApplication.shared.open(url) { ok in
            if !ok { model.show("Chrome is not installed on this iPhone.", error: true) }
        }
    }

    private let steps: [(String, String, String)] = [
        ("trash", "Empty Recently Deleted", "Photos > Albums > Recently Deleted > Select > Delete All. Space from deleted videos and photos comes back only after this."),
        ("message", "Large attachments in Messages", "Settings > General > iPhone Storage > Messages > Review Large Attachments. Swipe left to delete."),
        ("clock.arrow.circlepath", "Keep messages for 1 year", "Settings > Apps > Messages > Keep Messages > 1 Year. Older conversations and their media go away."),
        ("bubble.left.and.bubble.right", "WhatsApp media", "WhatsApp > Settings > Storage and Data > Manage Storage. Start with Larger than 5 MB and Forwarded many times."),
        ("globe", "Chrome cache", "Chrome > ··· > Settings > Privacy and security > Delete browsing data. Time range: All time. Tick only Cached images and files, then Delete data. Often frees several GB."),
        ("safari", "Safari data", "Settings > Apps > Safari > Clear History and Website Data. Logs you out of websites."),
        ("arrow.down.app", "Offload unused apps", "Settings > General > iPhone Storage > Offload Unused Apps. Apps are removed, documents and data stay."),
    ]

    var body: some View {
        let done = Set(doneRaw.split(separator: ",").map(String.init))
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Guided cleanup").font(.system(size: 30, weight: .heavy))
                Text("iOS keeps these areas closed to every app. Follow the steps and tick them off.")
                    .font(.system(size: 14)).foregroundColor(Theme.dim)
                ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                    let on = done.contains("\(i)")
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            var d = done
                            if on { d.remove("\(i)") } else { d.insert("\(i)") }
                            doneRaw = d.sorted().joined(separator: ",")
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: s.0).font(.system(size: 17)).frame(width: 40, height: 40)
                                    .background(RoundedRectangle(cornerRadius: 11).fill(Theme.button))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(s.1).font(.system(size: 15, weight: .semibold)).strikethrough(on, color: Theme.dim)
                                    Text(s.2).font(.system(size: 13)).foregroundColor(Theme.dim).fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                                CheckDot(on: on).padding(.top, 9)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if s.1 == "Chrome cache" {
                            PillButton(title: "Open Chrome", style: .primary) { openChrome() }
                                .padding(.leading, 52)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.line))
                }
                PillButton(title: "Open Settings") {
                    let fallback = URL(string: UIApplication.openSettingsURLString)!
                    if let url = URL(string: "App-prefs:") {
                        UIApplication.shared.open(url) { ok in if !ok { UIApplication.shared.open(fallback) } }
                    } else {
                        UIApplication.shared.open(fallback)
                    }
                }
                .padding(.top, 4)
                if !doneRaw.isEmpty {
                    Button("Reset ticks") { doneRaw = "" }.font(.system(size: 13)).foregroundColor(Theme.dim)
                }
            }
            .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}
