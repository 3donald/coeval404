import SwiftUI
import Photos

struct MediaItem: Identifiable, Hashable {
    let id: String          // PHAsset localIdentifier
    let size: Int
    let date: Date?
    let duration: Double
    let favorite: Bool
    var demoHue: Double = 0
}

struct DupGroup: Identifiable, Hashable {
    let id: String
    let date: Date?
    let isBurst: Bool
    let keep: MediaItem
    let extras: [MediaItem]
    var extrasSize: Int { extras.reduce(0) { $0 + $1.size } }
}

/// Reads the photo library and the app's own files. iOS keeps everything else (system data,
/// other apps' caches) closed to every app, so those are covered by the guided steps instead.
@MainActor
final class StorageModel: ObservableObject {
    @Published var authorized: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var scanning: String?
    @Published var progress: Double = 0
    @Published var scanned = false

    @Published var totalBytes = 0
    @Published var freeBytes = 0
    @Published var photosBytes = 0
    @Published var videosBytes = 0

    @Published var videos: [MediaItem] = []
    @Published var screenshots: [MediaItem] = []
    @Published var recordings: [MediaItem] = []
    @Published var groups: [DupGroup] = []
    @Published var tempBytes = 0
    @Published var savedBytes = 0

    let demo = ProcessInfo.processInfo.arguments.contains("-demo")
    static let bigVideo = 100 * 1_000_000

    init() {
        readDisk()
        readAppFiles()
        if demo { loadDemo() }
    }

    var bigVideos: [MediaItem] { videos.filter { $0.size >= Self.bigVideo } }
    var bigVideosBytes: Int { bigVideos.reduce(0) { $0 + $1.size } }
    var dupBytes: Int { groups.reduce(0) { $0 + $1.extrasSize } }
    var dupCount: Int { groups.reduce(0) { $0 + $1.extras.count } }
    var shotsBytes: Int { (screenshots + recordings).reduce(0) { $0 + $1.size } }
    var appBytes: Int { tempBytes + savedBytes }
    var freeable: Int { bigVideosBytes + dupBytes + shotsBytes + appBytes }
    var usedBytes: Int { max(0, totalBytes - freeBytes) }

    // MARK: Disk and app files

    func readDisk() {
        if demo { return }
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            totalBytes = v.volumeTotalCapacity ?? 0
            freeBytes = Int(v.volumeAvailableCapacityForImportantUsage ?? 0)
        }
    }

    nonisolated static func folderSize(_ url: URL) -> Int {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total = 0
        for case let f as URL in e {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += v?.totalFileAllocatedSize ?? 0 }
        }
        return total
    }

    static var tempFolders: [URL] {
        [FileManager.default.temporaryDirectory,
         FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]]
    }

    func readAppFiles() {
        if demo { return }
        tempBytes = Self.tempFolders.reduce(0) { $0 + Self.folderSize($1) }
        savedBytes = Self.folderSize(MailService.saveRoot)
    }

    func clearTemp() -> Int {
        let before = tempBytes
        for dir in Self.tempFolders {
            for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: f)
            }
        }
        URLCache.shared.removeAllCachedResponses()
        readAppFiles()
        readDisk()
        return max(0, before - tempBytes)
    }

    func deleteSaved() -> Int {
        let before = savedBytes
        try? FileManager.default.removeItem(at: MailService.saveRoot)
        readAppFiles()
        readDisk()
        return max(0, before - savedBytes)
    }

    // MARK: Photo library

    func requestAccess() async -> Bool {
        if demo { return true }
        let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorized = s
        return s == .authorized || s == .limited
    }

    struct ScanResult: Sendable {
        var photos = 0, videosTotal = 0
        var videos: [MediaItem] = [], shots: [MediaItem] = [], recs: [MediaItem] = []
        var groups: [DupGroup] = []
    }

    func scan() async {
        if demo { loadDemo(); return }
        guard scanning == nil else { return }
        guard await requestAccess() else { return }
        scanning = "Reading the photo library..."
        progress = 0
        let result = await Task.detached(priority: .userInitiated) { () -> ScanResult in
            await StorageModel.runScan { text, p in
                await MainActor.run { [weak self] in
                    self?.scanning = text
                    self?.progress = p
                }
            }
        }.value
        photosBytes = result.photos
        videosBytes = result.videosTotal
        videos = result.videos.sorted { $0.size > $1.size }
        screenshots = result.shots.sorted { $0.size > $1.size }
        recordings = result.recs.sorted { $0.size > $1.size }
        groups = result.groups.sorted { $0.extrasSize > $1.extrasSize }
        readDisk()
        readAppFiles()
        scanned = true
        scanning = nil
    }

    nonisolated static func size(of asset: PHAsset) -> Int {
        PHAssetResource.assetResources(for: asset).reduce(0) { sum, r in
            sum + ((r.value(forKey: "fileSize") as? NSNumber)?.intValue ?? 0)
        }
    }

    nonisolated static func runScan(report: @escaping @Sendable (String, Double) async -> Void) async -> ScanResult {
        var r = ScanResult()
        let opts = PHFetchOptions()
        opts.includeAllBurstAssets = true
        opts.includeHiddenAssets = false
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let all = PHAsset.fetchAssets(with: opts)
        let count = all.count
        var photosForHash: [(PHAsset, MediaItem)] = []
        var bursts: [String: [(PHAsset, MediaItem)]] = [:]

        for i in 0..<count {
            let a = all.object(at: i)
            let item = MediaItem(id: a.localIdentifier, size: size(of: a), date: a.creationDate,
                                 duration: a.duration, favorite: a.isFavorite)
            if a.mediaType == .video {
                r.videosTotal += item.size
                if a.mediaSubtypes.contains(.videoScreenRecording) { r.recs.append(item) } else { r.videos.append(item) }
            } else if a.mediaType == .image {
                r.photos += item.size
                if a.mediaSubtypes.contains(.photoScreenshot) {
                    r.shots.append(item)
                } else if let b = a.burstIdentifier {
                    bursts[b, default: []].append((a, item))
                } else {
                    photosForHash.append((a, item))
                }
            }
            if i % 200 == 0 { await report("Reading the photo library... \(i) of \(count)", Double(i) / Double(max(count, 1)) * 0.5) }
        }

        // Bursts: keep the photo iOS shows (or the one picked), the hidden frames can go.
        for (b, frames) in bursts where frames.count > 1 {
            let keep = frames.first { $0.0.representsBurst || $0.0.burstSelectionTypes.contains(.userPick) } ?? frames[0]
            let extras = frames.filter { $0.1.id != keep.1.id }.map(\.1)
            r.groups.append(DupGroup(id: "burst-" + b, date: keep.1.date, isBurst: true, keep: keep.1, extras: extras))
        }

        // Near-identical photos: compare each photo with the ones taken right before it.
        let manager = PHImageManager.default()
        let req = PHImageRequestOptions()
        req.isSynchronous = true
        req.deliveryMode = .fastFormat
        req.resizeMode = .fast
        req.isNetworkAccessAllowed = false
        var current: [(PHAsset, MediaItem, UInt64)] = []
        func flush() {
            if current.count > 1 {
                let keep = current.max { a, b in
                    let sa = (a.1.favorite ? 1 : 0, a.0.pixelWidth * a.0.pixelHeight, a.1.size)
                    let sb = (b.1.favorite ? 1 : 0, b.0.pixelWidth * b.0.pixelHeight, b.1.size)
                    return sa < sb
                }!
                let extras = current.filter { $0.1.id != keep.1.id && !$0.1.favorite }.map(\.1)
                if !extras.isEmpty {
                    r.groups.append(DupGroup(id: "dup-" + keep.1.id, date: keep.1.date, isBurst: false, keep: keep.1, extras: extras))
                }
            }
            current = []
        }
        let total = photosForHash.count
        for (i, pair) in photosForHash.enumerated() {
            var hash: UInt64?
            manager.requestImage(for: pair.0, targetSize: CGSize(width: 64, height: 64), contentMode: .aspectFill, options: req) { img, _ in
                if let cg = img?.cgImage { hash = ImageHash.dHash(cg) }
            }
            guard let h = hash else { flush(); continue }
            if let last = current.last, let d1 = last.1.date, let d2 = pair.1.date,
               d2.timeIntervalSince(d1) < 120, ImageHash.distance(last.2, h) <= 6,
               ImageHash.distance(current[0].2, h) <= 10 {
                current.append((pair.0, pair.1, h))
            } else {
                flush()
                current = [(pair.0, pair.1, h)]
            }
            if i % 100 == 0 { await report("Comparing photos... \(i) of \(total)", 0.5 + Double(i) / Double(max(total, 1)) * 0.5) }
        }
        flush()
        return r
    }

    /// iOS asks for confirmation itself. Deleted items go to Recently Deleted for 30 days.
    func delete(_ ids: Set<String>) async -> Bool {
        guard !ids.isEmpty else { return false }
        if demo {
            removeFromLists(ids)
            return true
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
        } catch {
            return false
        }
        removeFromLists(ids)
        readDisk()
        return true
    }

    private func removeFromLists(_ ids: Set<String>) {
        videos.removeAll { ids.contains($0.id) }
        screenshots.removeAll { ids.contains($0.id) }
        recordings.removeAll { ids.contains($0.id) }
        groups = groups.compactMap { g in
            let extras = g.extras.filter { !ids.contains($0.id) }
            if ids.contains(g.keep.id) || extras.isEmpty { return nil }
            return DupGroup(id: g.id, date: g.date, isBurst: g.isBurst, keep: g.keep, extras: extras)
        }
    }

    // MARK: Demo data for simulator screenshots

    private func loadDemo() {
        totalBytes = 256_000_000_000
        freeBytes = 24_600_000_000
        photosBytes = 97_000_000_000
        videosBytes = 56_000_000_000
        tempBytes = 380_000_000
        savedBytes = 1_820_000_000
        func d(_ days: Double) -> Date { Date().addingTimeInterval(-days * 86_400) }
        let sizes = [2_100, 1_700, 1_100, 980, 870, 812, 640, 598, 544, 501, 476, 430, 388, 350, 210, 160]
        videos = sizes.enumerated().map { i, mb in
            MediaItem(id: "v\(i)", size: mb * 1_000_000, date: d(Double(i * 9 + 3)), duration: Double(mb) / 2.4, favorite: false, demoHue: Double(i) / 16)
        }
        screenshots = (0..<40).map { i in MediaItem(id: "s\(i)", size: 1_400_000 + i * 20_000, date: d(Double(i)), duration: 0, favorite: false, demoHue: 0.6) }
        recordings = (0..<6).map { i in MediaItem(id: "r\(i)", size: 180_000_000 - i * 20_000_000, date: d(Double(i * 5)), duration: 60, favorite: false, demoHue: 0.75) }
        func g(_ id: String, _ n: Int, _ hue: Double, _ days: Double, burst: Bool) -> DupGroup {
            let items = (0..<n).map { k in MediaItem(id: "\(id)-\(k)", size: 9_500_000 - k * 200_000, date: d(days), duration: 0, favorite: false, demoHue: hue) }
            return DupGroup(id: id, date: d(days), isBurst: burst, keep: items[0], extras: Array(items.dropFirst()))
        }
        groups = [g("g1", 4, 0.08, 1, burst: false), g("g2", 3, 0.55, 5, burst: false), g("g3", 12, 0.62, 13, burst: true), g("g4", 5, 0.33, 20, burst: false)]
        scanned = true
    }
}

enum ImageHash {
    /// 64-bit difference hash of a 9x8 grayscale version of the image.
    static func dHash(_ image: CGImage) -> UInt64? {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<h {
            for x in 0..<(w - 1) {
                if pixels[y * w + x] > pixels[y * w + x + 1] { hash |= bit }
                bit <<= 1
            }
        }
        return hash
    }

    static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
}
