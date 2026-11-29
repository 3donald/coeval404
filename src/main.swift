// Rimuovi Metadati Web
// App nativa per macOS (10.15+). Toglie da file e cartelle i dati di download
// (provenienza web, quarantena, data di download), le info interne dei file
// Office (autore, titolo, descrizione, azienda...) e dei PDF (autore, titolo,
// programma di creazione, software di codifica). Poi fa rileggere il file a
// Spotlight, cosi la finestra Info del Finder si aggiorna.

import Cocoa
import PDFKit
import Darwin

// MARK: - Pulizia

let targetAttrs: [(String, String)] = [
    ("com.apple.metadata:kMDItemWhereFroms", "provenienza web"),
    ("com.apple.quarantine", "quarantena"),
    ("com.apple.metadata:kMDItemDownloadedDate", "data di download"),
]

let officeExt: Set<String> = ["docx", "docm", "dotx", "xlsx", "xlsm", "xltx", "pptx", "pptm", "ppsx", "potx"]
let coreFields: [(String, String)] = [
    ("dc:creator", "autore"), ("cp:lastModifiedBy", "ultima modifica di"),
    ("dc:description", "descrizione"), ("dc:subject", "oggetto"), ("dc:title", "titolo"),
    ("cp:keywords", "parole chiave"), ("cp:category", "categoria"),
]
let appFields: [(String, String)] = [("Company", "azienda"), ("Manager", "responsabile")]

enum Outcome { case ok, empty, failed }

struct CleanResult {
    let path: String
    let outcome: Outcome
    let detail: String
}

struct CleanError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

let permissionHint = "permesso negato: aggiungi Rimuovi Metadati Web in Preferenze di Sistema > Sicurezza e Privacy > Privacy > Accesso completo al disco"

func posixError(_ code: Int32) -> CleanError {
    if code == EPERM || code == EACCES { return CleanError(permissionHint) }
    return CleanError(String(cString: strerror(code)))
}

func listAttrs(_ path: String) throws -> [String] {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    if size < 0 { throw posixError(errno) }
    if size == 0 { return [] }
    var buf = [CChar](repeating: 0, count: size)
    let n = listxattr(path, &buf, size, XATTR_NOFOLLOW)
    if n < 0 { throw posixError(errno) }
    return buf[0..<n].split(separator: 0).map { slice in
        String(decoding: slice.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Toglie gli attributi di download. Ritorna le etichette tolte.
func cleanAttrs(_ path: String) throws -> [String] {
    let present = Set(try listAttrs(path))
    let found = targetAttrs.filter { present.contains($0.0) }
    if found.isEmpty { return [] }
    var lastError: CleanError?
    for (name, _) in found {
        if removexattr(path, name, XATTR_NOFOLLOW) != 0 { lastError = posixError(errno) }
    }
    let left = Set(try listAttrs(path))
    if targetAttrs.contains(where: { left.contains($0.0) }) {
        throw lastError ?? CleanError("dati di download ancora presenti")
    }
    return found.map { $0.1 }
}

@discardableResult
func run(_ tool: String, _ args: [String], cwd: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    if let cwd = cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let errPipe = Pipe()
    p.standardError = errPipe
    p.standardOutput = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "\(error)") }
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: errData, as: UTF8.self))
}

/// Riscrive il contenuto del file al suo posto: tag del Finder e data di creazione restano.
func overwriteInPlace(_ path: String, with source: String) throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: source))
    guard let fh = FileHandle(forWritingAtPath: path) else { throw CleanError(permissionHint) }
    fh.truncateFile(atOffset: 0)
    fh.write(data)
    fh.synchronizeFile()
    fh.closeFile()
}

func tmpSibling(_ path: String, ext: String) -> String {
    let url = URL(fileURLWithPath: path)
    return url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".rmw-tmp." + ext).path
}

/// Svuota i campi indicati in un XML. Ritorna (xml nuovo, etichette tolte).
func blankFields(_ xml: String, _ fields: [(String, String)]) -> (String, [String]) {
    var s = xml
    var removed: [String] = []
    for (tag, label) in fields {
        let pattern = "(<" + NSRegularExpression.escapedPattern(for: tag) + "(?:\\s[^>]*)?>)(.*?)(</" + NSRegularExpression.escapedPattern(for: tag) + ">)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { continue }
        let ns = s as NSString
        let matches = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
        let hit = matches.contains { m in
            !ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if hit {
            s = re.stringByReplacingMatches(in: s, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "$1$3")
            removed.append(label)
        }
    }
    return (s, removed)
}

func cleanOffice(_ path: String) throws -> [String] {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("rmw-" + UUID().uuidString).path
    try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tmp) }
    run("/usr/bin/unzip", ["-o", "-qq", path, "docProps/core.xml", "docProps/app.xml", "-d", tmp])
    var removed: [String] = []
    var changed: [String] = []
    for (part, fields) in [("docProps/core.xml", coreFields), ("docProps/app.xml", appFields)] {
        let partPath = tmp + "/" + part
        guard let data = fm.contents(atPath: partPath) else { continue }
        let xml = String(decoding: data, as: UTF8.self)
        let (newXml, got) = blankFields(xml, fields)
        if !got.isEmpty {
            try newXml.write(toFile: partPath, atomically: true, encoding: .utf8)
            removed += got
            changed.append(part)
        }
    }
    if changed.isEmpty { return [] }
    let work = tmpSibling(path, ext: "zip")
    try? fm.removeItem(atPath: work)
    defer { try? fm.removeItem(atPath: work) }
    do { try fm.copyItem(atPath: path, toPath: work) } catch { throw CleanError(permissionHint) }
    let (zs, zerr) = run("/usr/bin/zip", ["-q", "-X", work] + changed, cwd: tmp)
    if zs != 0 { throw CleanError("aggiornamento del documento non riuscito, file lasciato com'era (\(zerr.trimmingCharacters(in: .whitespacesAndNewlines)))") }
    let (ts, _) = run("/usr/bin/unzip", ["-tqq", work])
    if ts != 0 { throw CleanError("copia di controllo non valida, file lasciato com'era") }
    try overwriteInPlace(path, with: work)
    return removed
}

func pdfText(_ v: Any) -> String {
    if let a = v as? [Any] { return a.map { "\($0)" }.joined(separator: " ") }
    return "\(v)"
}

func fileContains(_ path: String, _ needle: String) -> Bool {
    guard let d = FileManager.default.contents(atPath: path) else { return false }
    return d.range(of: Data(needle.utf8)) != nil
}

/// Cancella dal file la voce /Producer (software di codifica) sostituendola con spazi:
/// le posizioni dei byte restano uguali, quindi il PDF resta valido.
func blankProducer(_ data: Data) -> Data? {
    var b = [UInt8](data)
    let key = Array("/Producer".utf8)
    let n = b.count
    var changed = false
    var i = 0
    func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 || c == 0x0C || c == 0x00 }
    while i + key.count < n {
        if b[i] == 0x2F {
            var match = true
            for k in 0..<key.count where b[i + k] != key[k] { match = false; break }
            if match {
                var j = i + key.count
                while j < n && isSpace(b[j]) { j += 1 }
                var end = -1
                if j < n && b[j] == 0x28 {            // stringa (....)
                    var depth = 0
                    var k = j
                    while k < n {
                        let c = b[k]
                        if c == 0x5C { k += 2; continue }
                        if c == 0x28 { depth += 1 }
                        else if c == 0x29 { depth -= 1; if depth == 0 { end = k; break } }
                        k += 1
                    }
                } else if j + 1 < n && b[j] == 0x3C && b[j + 1] != 0x3C {   // stringa <hex>
                    var k = j
                    while k < n && b[k] != 0x3E { k += 1 }
                    if k < n { end = k }
                }
                if end > 0 {
                    for x in i...end { b[x] = 0x20 }
                    changed = true
                    i = end + 1
                    continue
                }
            }
        }
        i += 1
    }
    return changed ? Data(b) : nil
}

func cleanPDF(_ path: String) throws -> [String] {
    let fields: [(PDFDocumentAttribute, String)] = [
        (.authorAttribute, "autore"), (.creatorAttribute, "creato con"),
        (.producerAttribute, "software di codifica"), (.titleAttribute, "titolo"),
        (.subjectAttribute, "oggetto"), (.keywordsAttribute, "parole chiave"),
    ]
    var removed: [String] = []
    var producerPresent = false
    let xmpBefore = fileContains(path, "x:xmpmeta")
    let tmp = tmpSibling(path, ext: "pdf")
    try? FileManager.default.removeItem(atPath: tmp)
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let fm = FileManager.default

    // 1. legge i campi; se serve, riscrive il PDF senza di essi
    let (pageTotal, rewrote): (Int, Bool) = try autoreleasepool {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { throw CleanError("PDF non leggibile") }
        if doc.isEncrypted { throw CleanError("PDF protetto da password, lasciato com'era") }
        let attrs = doc.documentAttributes ?? [:]
        for (key, label) in fields {
            guard let v = attrs[key.rawValue] ?? attrs[AnyHashable(key)] else { continue }
            let t = pdfText(v).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { continue }
            if key == .producerAttribute { producerPresent = true }
            // la firma di macOS da sola si toglie senza riscrivere il PDF (passo 2)
            if t.contains("Quartz PDFContext") { continue }
            removed.append(label)
        }
        let n = doc.pageCount
        if removed.isEmpty && !xmpBefore { return (n, false) }
        var keep: [AnyHashable: Any] = [:]
        for key in [PDFDocumentAttribute.creationDateAttribute, .modificationDateAttribute] {
            if let v = attrs[key.rawValue] ?? attrs[AnyHashable(key)] { keep[key.rawValue] = v }
        }
        doc.documentAttributes = keep
        if !doc.write(to: URL(fileURLWithPath: tmp)) { throw CleanError("scrittura non riuscita, file lasciato com'era") }
        return (n, true)
    }
    if !rewrote && !producerPresent { return [] }

    // 2. toglie la voce "software di codifica" che macOS aggiunge salvando
    let source = rewrote ? tmp : path
    guard let data = fm.contents(atPath: source) else { throw CleanError("PDF non leggibile") }
    if let patched = blankProducer(data) {
        do { try patched.write(to: URL(fileURLWithPath: tmp)) } catch { throw CleanError(permissionHint) }
        if !removed.contains("software di codifica") { removed.append("software di codifica") }
    } else if !rewrote {
        return []
    }

    // 3. controllo: la copia si apre e ha le stesse pagine
    let ok: Bool = autoreleasepool {
        guard let check = PDFDocument(url: URL(fileURLWithPath: tmp)) else { return false }
        return check.pageCount == pageTotal
    }
    if !ok { throw CleanError("copia di controllo non valida, file lasciato com'era") }
    if xmpBefore && !fileContains(tmp, "x:xmpmeta") { removed.append("metadati XMP") }
    if removed.isEmpty { return [] }
    try overwriteInPlace(path, with: tmp)
    return removed
}

func refreshIndex(_ path: String) {
    utimes(path, nil)
    run("/usr/bin/mdimport", [path])
}

func isSymlink(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
}

func isRegularFile(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
}

func process(_ path: String) -> CleanResult {
    var notes: [String] = []
    var errors: [String] = []
    let ext = (path as NSString).pathExtension.lowercased()
    if isRegularFile(path) && !(path as NSString).lastPathComponent.hasPrefix(".") {
        if officeExt.contains(ext) {
            do {
                let r = try cleanOffice(path)
                if !r.isEmpty { notes.append("tolto dal documento: " + r.joined(separator: ", ")) }
            } catch { errors.append("info interne: \(error)") }
        } else if ext == "pdf" {
            do {
                let r = try cleanPDF(path)
                if !r.isEmpty { notes.append("tolto dal PDF: " + r.joined(separator: ", ")) }
            } catch { errors.append("info interne: \(error)") }
        }
    }
    do {
        let r = try cleanAttrs(path)
        if !r.isEmpty { notes.append("tolto: " + r.joined(separator: ", ")) }
    } catch { errors.append("\(error)") }
    if !notes.isEmpty && !isSymlink(path) { refreshIndex(path) }
    if !errors.isEmpty { return CleanResult(path: path, outcome: .failed, detail: (errors + notes).joined(separator: "; ")) }
    if !notes.isEmpty { return CleanResult(path: path, outcome: .ok, detail: notes.joined(separator: "; ")) }
    return CleanResult(path: path, outcome: .empty, detail: "niente da togliere")
}

/// Il percorso stesso piu, per le cartelle, tutto quello che contengono.
func expand(_ path: String) -> [String] {
    var out = [path]
    var isDir: ObjCBool = false
    if !isSymlink(path) && FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue {
        if let en = FileManager.default.enumerator(atPath: path) {
            for case let rel as String in en { out.append((path as NSString).appendingPathComponent(rel)) }
        }
    }
    return out
}

// MARK: - Modalita test da riga di comando (usata solo per le prove automatiche)

if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--clean" {
    var failed = false
    for p in CommandLine.arguments.dropFirst(2) {
        for item in expand(p) {
            let r = process(item)
            if r.outcome == .failed { failed = true }
            if r.outcome != .empty { print("\(r.outcome == .ok ? "OK" : "ERR")\t\(item)\t\(r.detail)") }
        }
    }
    exit(failed ? 1 : 0)
}

// MARK: - Interfaccia

func hex(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
}

let cBG = hex(0x111111), cPanel = hex(0x1c1c1c), cFG = hex(0xf2f2f2), cMuted = hex(0x8c8c8c)
let cGreen = hex(0x5fd38d), cRed = hex(0xff6b6b), cBorder = hex(0x3a3a3a), cHover = hex(0x2a2a2a)

final class DropView: NSView {
    var onDrop: (([String]) -> Void)?
    var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        cBG.setFill()
        bounds.fill()
        if highlighted {
            let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 10, yRadius: 10)
            cGreen.setStroke()
            r.lineWidth = 2
            r.stroke()
        }
    }

    private func urls(_ info: NSDraggingInfo) -> [String] {
        let objs = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return objs.map { $0.path }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if urls(sender).isEmpty { return [] }
        highlighted = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        let list = urls(sender)
        if list.isEmpty { return false }
        onDrop?(list)
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var dropLabel: NSTextField!
    var dropBox: NSView!
    var status: NSTextField!
    var log: NSTextView!
    let worker = DispatchQueue(label: "rimuovi.metadati.worker")
    var pending = 0
    var counts = (ok: 0, empty: 0, failed: 0)
    var pendingOpen: [String] = []
    var ready = false

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        buildWindow()
        ready = true
        if !pendingOpen.isEmpty { enqueue(pendingOpen); pendingOpen = [] }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    // File trascinati sull'icona nel Dock o nel Finder
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        if ready { enqueue(filenames) } else { pendingOpen += filenames }
        sender.reply(toOpenOrPrint: .success)
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Informazioni su Rimuovi Metadati Web", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Nascondi", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Esci da Rimuovi Metadati Web", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Scegli file…", action: #selector(pickFiles), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Scegli cartella…", action: #selector(pickFolder), keyEquivalent: "O")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Chiudi", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Modifica")
        editMenu.addItem(withTitle: "Copia", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Seleziona tutto", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        NSApp.mainMenu = main
    }

    func label(_ text: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 540),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Rimuovi Metadati Web"
        window.minSize = NSSize(width: 520, height: 440)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = cBG
        window.center()

        let root = DropView(frame: window.contentView!.bounds)
        root.onDrop = { [weak self] paths in self?.enqueue(paths) }
        window.contentView = root

        dropBox = NSView()
        dropBox.wantsLayer = true
        dropBox.layer?.backgroundColor = cPanel.cgColor
        dropBox.layer?.borderColor = cBorder.cgColor
        dropBox.layer?.borderWidth = 1
        dropBox.layer?.cornerRadius = 10
        dropBox.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dropBox)

        dropLabel = label("Trascina qui file o cartelle", size: 20, color: cFG, weight: .medium)
        dropLabel.alignment = .center
        let sub = label("provenienza web, quarantena, data di download, info di Office e PDF", size: 12, color: cMuted)
        sub.alignment = .center
        dropBox.addSubview(dropLabel)
        dropBox.addSubview(sub)

        let bFiles = button("Scegli file…", #selector(pickFiles))
        let bFolder = button("Scegli cartella…", #selector(pickFolder))
        let bClear = button("Svuota elenco", #selector(clearLog))
        [bFiles, bFolder, bClear].forEach { root.addSubview($0) }

        status = label("Pronto", size: 12, color: cMuted)
        root.addSubview(status)

        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = true
        scroll.backgroundColor = cPanel
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        log = (scroll.documentView as! NSTextView)
        log.isEditable = false
        log.drawsBackground = true
        log.backgroundColor = cPanel
        log.textContainerInset = NSSize(width: 10, height: 8)
        log.unregisterDraggedTypes()
        root.addSubview(scroll)

        let m: CGFloat = 16
        NSLayoutConstraint.activate([
            dropBox.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            dropBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            dropBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            dropBox.heightAnchor.constraint(equalToConstant: 130),
            dropLabel.centerXAnchor.constraint(equalTo: dropBox.centerXAnchor),
            dropLabel.centerYAnchor.constraint(equalTo: dropBox.centerYAnchor, constant: -10),
            sub.centerXAnchor.constraint(equalTo: dropBox.centerXAnchor),
            sub.topAnchor.constraint(equalTo: dropLabel.bottomAnchor, constant: 8),
            sub.leadingAnchor.constraint(greaterThanOrEqualTo: dropBox.leadingAnchor, constant: 12),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: dropBox.trailingAnchor, constant: -12),

            bFiles.topAnchor.constraint(equalTo: dropBox.bottomAnchor, constant: 12),
            bFiles.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m - 6),
            bFolder.centerYAnchor.constraint(equalTo: bFiles.centerYAnchor),
            bFolder.leadingAnchor.constraint(equalTo: bFiles.trailingAnchor, constant: 4),
            bClear.centerYAnchor.constraint(equalTo: bFiles.centerYAnchor),
            bClear.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -(m - 6)),
            bClear.leadingAnchor.constraint(greaterThanOrEqualTo: bFolder.trailingAnchor, constant: 8),

            status.topAnchor.constraint(equalTo: bFiles.bottomAnchor, constant: 12),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            status.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),

            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
        ])
        window.makeKeyAndOrderFront(nil)
    }

    @objc func pickFiles() {
        let p = NSOpenPanel()
        p.title = "Scegli i file da pulire"
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.beginSheetModal(for: window) { r in
            if r == .OK { self.enqueue(p.urls.map { $0.path }) }
        }
    }

    @objc func pickFolder() {
        let p = NSOpenPanel()
        p.title = "Scegli la cartella da pulire"
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.beginSheetModal(for: window) { r in
            if r == .OK { self.enqueue(p.urls.map { $0.path }) }
        }
    }

    @objc func clearLog() {
        log.textStorage?.setAttributedString(NSAttributedString(string: ""))
        if pending == 0 { counts = (0, 0, 0); setStatus("Pronto", cMuted) }
    }

    func setStatus(_ t: String, _ c: NSColor) {
        status.stringValue = t
        status.textColor = c
    }

    func append(_ r: CleanResult) {
        let mark: String, color: NSColor
        switch r.outcome {
        case .ok: mark = "✓"; color = cGreen
        case .empty: mark = "–"; color = cMuted
        case .failed: mark = "✕"; color = cRed
        }
        let mono = NSFont(name: "Menlo", size: 11) ?? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: mark + " ", attributes: [.foregroundColor: color, .font: mono]))
        s.append(NSAttributedString(string: (r.path as NSString).lastPathComponent + "\n", attributes: [.foregroundColor: cFG, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)]))
        s.append(NSAttributedString(string: "   " + r.detail + "\n", attributes: [.foregroundColor: color, .font: mono]))
        log.textStorage?.append(s)
        log.scrollToEndOfDocument(nil)
    }

    /// Ogni rilascio va in coda: nessun file viene mai scartato.
    func enqueue(_ paths: [String]) {
        if paths.isEmpty { return }
        if pending == 0 { counts = (0, 0, 0) }
        pending += 1
        setStatus("Pulizia in corso…", cMuted)
        worker.async {
            for p in paths {
                for item in expand(p) {
                    let r = process(item)
                    let top = (item == p)
                    DispatchQueue.main.async {
                        switch r.outcome {
                        case .ok: self.counts.ok += 1
                        case .empty: self.counts.empty += 1
                        case .failed: self.counts.failed += 1
                        }
                        // dentro le cartelle mostra solo i file toccati o falliti
                        if r.outcome != .empty || top { self.append(r) }
                        self.setStatus("Pulizia in corso… \(self.counts.ok + self.counts.empty + self.counts.failed) elementi controllati", cMuted)
                    }
                }
            }
            DispatchQueue.main.async { self.batchDone() }
        }
    }

    func batchDone() {
        pending -= 1
        if pending > 0 { return }
        let c = counts
        setStatus("\(c.ok) puliti, \(c.empty) senza niente da togliere, \(c.failed) errori", c.failed > 0 ? cRed : cGreen)
        NSSound(named: c.failed > 0 ? "Basso" : "Glass")?.play()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
