// Remove Web Metadata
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
    ("com.apple.metadata:kMDItemWhereFroms", "where from"),
    ("com.apple.quarantine", "quarantine"),
    ("com.apple.metadata:kMDItemDownloadedDate", "download date"),
]

let officeExt: Set<String> = ["docx", "docm", "dotx", "xlsx", "xlsm", "xltx", "pptx", "pptm", "ppsx", "potx"]
let coreFields: [(String, String)] = [
    ("dc:creator", "author"), ("cp:lastModifiedBy", "last modified by"),
    ("dc:description", "description"), ("dc:subject", "subject"), ("dc:title", "title"),
    ("cp:keywords", "keywords"), ("cp:category", "category"),
]
let appFields: [(String, String)] = [("Company", "company"), ("Manager", "manager")]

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

let permissionHint = "permission denied: add Remove Web Metadata in System Preferences > Security & Privacy > Privacy > Full Disk Access"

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
        throw lastError ?? CleanError("download data still present")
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
    if zs != 0 { throw CleanError("document update failed, file left unchanged (\(zerr.trimmingCharacters(in: .whitespacesAndNewlines)))") }
    let (ts, _) = run("/usr/bin/unzip", ["-tqq", work])
    if ts != 0 { throw CleanError("verification copy invalid, file left unchanged") }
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

// MARK: - PDF: pulizia senza riscrivere il file
//
// I campi vengono sostituiti da spazi della stessa lunghezza: le posizioni dei
// byte restano uguali, quindi il PDF resta valido e immagini e font non vengono
// toccati (peso invariato). La riscrittura completa con PDFKit serve solo se i
// campi sono compressi dentro il file, e viene accettata solo se non lo appesantisce.

let pdfDelims: Set<UInt8> = Set("()<>[]{}/%".utf8)

func isPdfSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 || c == 0x0C || c == 0x00 }

/// Salta spazi e commenti PDF.
func pdfSkip(_ b: [UInt8], _ start: Int) -> Int {
    var k = start
    let n = b.count
    while k < n {
        if isPdfSpace(b[k]) { k += 1; continue }
        if b[k] == 0x25 { while k < n && b[k] != 0x0A && b[k] != 0x0D { k += 1 }; continue }
        break
    }
    return k
}

/// Fine di un token semplice (numero, nome, true, null...): indice dell'ultimo byte.
func pdfTokenEnd(_ b: [UInt8], _ j: Int) -> Int {
    var k = j
    while k < b.count && !isPdfSpace(b[k]) && !pdfDelims.contains(b[k]) { k += 1 }
    return k - 1
}

func isDigits(_ b: [UInt8], _ from: Int, _ to: Int) -> Bool {
    if to < from { return false }
    for x in from...to where b[x] < 0x30 || b[x] > 0x39 { return false }
    return true
}

/// Fine (inclusa) del valore PDF che inizia in j, oppure -1 se il valore e malformato.
func pdfValueEnd(_ b: [UInt8], _ j: Int, _ depth: Int = 0) -> Int {
    let n = b.count
    guard j < n, depth < 64 else { return -1 }
    switch b[j] {
    case 0x28:                                   // (stringa)
        var level = 0
        var k = j
        while k < n {
            let c = b[k]
            if c == 0x5C { k += 2; continue }
            if c == 0x28 { level += 1 } else if c == 0x29 { level -= 1; if level == 0 { return k } }
            k += 1
        }
        return -1
    case 0x3C:
        if j + 1 < n && b[j + 1] == 0x3C {       // << dizionario >>
            var k = j + 2
            while true {
                k = pdfSkip(b, k)
                guard k + 1 < n else { return -1 }
                if b[k] == 0x3E && b[k + 1] == 0x3E { return k + 1 }
                let e = pdfValueEnd(b, k, depth + 1)
                if e < 0 { return -1 }
                k = e + 1
            }
        }
        var k = j                                // <stringa esadecimale>
        while k < n && b[k] != 0x3E { k += 1 }
        return k < n ? k : -1
    case 0x5B:                                   // [ array ]
        var k = j + 1
        while true {
            k = pdfSkip(b, k)
            guard k < n else { return -1 }
            if b[k] == 0x5D { return k }
            let e = pdfValueEnd(b, k, depth + 1)
            if e < 0 { return -1 }
            k = e + 1
        }
    case 0x2F:                                   // /Nome
        return max(j, pdfTokenEnd(b, j + 1))
    default:
        let e = pdfTokenEnd(b, j)
        if e < j { return -1 }
        // riferimento indiretto "N G R"
        if isDigits(b, j, e) {
            let g = pdfSkip(b, e + 1)
            let ge = pdfTokenEnd(b, g)
            if ge >= g && isDigits(b, g, ge) {
                let r = pdfSkip(b, ge + 1)
                if r < n && b[r] == 0x52 && pdfTokenEnd(b, r) == r { return r }
            }
        }
        return e
    }
}

/// Tutte le posizioni di needle in b.
func pdfFind(_ b: [UInt8], _ needle: [UInt8], from: Int = 0) -> [Int] {
    var out: [Int] = []
    let m = needle.count
    let n = b.count
    guard m > 0, n >= m else { return out }
    let first = needle[0]
    var i = from
    while i <= n - m {
        if b[i] == first {
            var ok = true
            for k in 1..<m where b[i + k] != needle[k] { ok = false; break }
            if ok { out.append(i) }
        }
        i += 1
    }
    return out
}

/// Svuota il dizionario Info che inizia in start (<<): restano solo le date.
func blankInfoDict(_ b: inout [UInt8], _ start: Int) -> Bool {
    let keep: Set<String> = ["CreationDate", "ModDate", "Trapped"]
    var k = start + 2
    var changed = false
    while true {
        k = pdfSkip(b, k)
        guard k + 1 < b.count else { break }
        if b[k] == 0x3E && b[k + 1] == 0x3E { break }
        guard b[k] == 0x2F else { break }
        let keyEnd = pdfValueEnd(b, k)
        if keyEnd < k { break }
        let name = keyEnd > k ? String(decoding: b[(k + 1)...keyEnd], as: UTF8.self) : ""
        let v = pdfSkip(b, keyEnd + 1)
        let vEnd = pdfValueEnd(b, v)
        if vEnd < v { break }
        if !keep.contains(name) {
            for x in k...vEnd { b[x] = 0x20 }
            changed = true
        }
        k = vEnd + 1
    }
    return changed
}

/// Trova gli oggetti Info indicati nei trailer (anche quelli degli aggiornamenti) e li svuota.
func blankInfoObjects(_ b: inout [UInt8]) -> Bool {
    var refs = Set<String>()
    for i in pdfFind(b, Array("/Info".utf8)) {
        let after = i + 5
        guard after < b.count, isPdfSpace(b[after]) || pdfDelims.contains(b[after]) else { continue }
        let v = pdfSkip(b, after)
        let e = pdfValueEnd(b, v)
        guard e > v, b[e] == 0x52 else { continue }
        let parts = String(decoding: b[v..<e], as: UTF8.self).split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" })
        if parts.count == 2 { refs.insert(String(parts[0]) + " " + String(parts[1])) }
    }
    var changed = false
    for r in refs {
        let header = Array((r + " obj").utf8)
        for i in pdfFind(b, header) {
            if i > 0 && b[i - 1] >= 0x30 && b[i - 1] <= 0x39 { continue }
            let d = pdfSkip(b, i + header.count)
            guard d + 1 < b.count, b[d] == 0x3C, b[d + 1] == 0x3C else { continue }
            if blankInfoDict(&b, d) { changed = true }
        }
    }
    return changed
}

/// Svuota i pacchetti XMP non compressi (autore, programma, cronologia di salvataggio...).
func blankXMP(_ b: inout [UInt8]) -> Bool {
    var changed = false
    for (open, close) in [("<x:xmpmeta", "</x:xmpmeta>"), ("<x:xapmeta", "</x:xapmeta>")] {
        let closeBytes = Array(close.utf8)
        for i in pdfFind(b, Array(open.utf8)) {
            guard b[i] == 0x3C else { continue }   // gia svuotato da un giro precedente
            guard let j = pdfFind(b, closeBytes, from: i).first else { continue }
            for x in i..<(j + closeBytes.count) { b[x] = 0x20 }
            changed = true
        }
    }
    return changed
}

/// Toglie ogni voce /Producer rimasta (es. "Quartz PDFContext" di macOS).
func blankProducer(_ b: inout [UInt8]) -> Bool {
    var changed = false
    for i in pdfFind(b, Array("/Producer".utf8)) {
        guard b[i] == 0x2F else { continue }
        let v = pdfSkip(b, i + 9)
        guard v < b.count, b[v] == 0x28 || (b[v] == 0x3C && (v + 1 >= b.count || b[v + 1] != 0x3C)) else { continue }
        let e = pdfValueEnd(b, v)
        if e < v { continue }
        for x in i...e { b[x] = 0x20 }
        changed = true
    }
    return changed
}

let pdfFields: [(PDFDocumentAttribute, String)] = [
    (.authorAttribute, "author"), (.creatorAttribute, "content creator"),
    (.producerAttribute, "encoding software"), (.titleAttribute, "title"),
    (.subjectAttribute, "subject"), (.keywordsAttribute, "keywords"),
]

/// Etichette dei campi presenti e non vuoti.
func pdfFieldsPresent(_ doc: PDFDocument) -> [String] {
    let attrs = doc.documentAttributes ?? [:]
    var out: [String] = []
    for (key, label) in pdfFields {
        guard let v = attrs[key.rawValue] ?? attrs[AnyHashable(key)] else { continue }
        if !pdfText(v).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(label) }
    }
    return out
}

func megabytes(_ n: Int) -> String { String(format: "%.1f MB", Double(n) / 1_048_576) }

/// Risultato della pulizia PDF: campi tolti ed eventuale avviso.
struct PDFClean { var removed: [String]; var warning: String? }

func cleanPDF(_ path: String) throws -> PDFClean {
    let fm = FileManager.default
    guard let original = fm.contents(atPath: path) else { throw CleanError("PDF could not be read") }
    let tmp = tmpSibling(path, ext: "pdf")
    try? fm.removeItem(atPath: tmp)
    defer { try? fm.removeItem(atPath: tmp) }

    // 1. legge i campi presenti
    let (pageTotal, found): (Int, [String]) = try autoreleasepool {
        guard let doc = PDFDocument(data: original) else { throw CleanError("PDF could not be read") }
        if doc.isEncrypted { throw CleanError("password-protected PDF, left unchanged") }
        return (doc.pageCount, pdfFieldsPresent(doc))
    }

    // 2. svuota i campi direttamente nei byte, senza riscrivere il file
    var b = [UInt8](original)
    let infoChanged = blankInfoObjects(&b)
    let xmpChanged = blankXMP(&b)
    let producerChanged = blankProducer(&b)
    var data = original
    var removed: [String] = []
    if infoChanged || xmpChanged || producerChanged {
        let patched = Data(b)
        let (ok, left): (Bool, [String]) = autoreleasepool {
            guard let check = PDFDocument(data: patched), check.pageCount == pageTotal else { return (false, []) }
            return (true, pdfFieldsPresent(check))
        }
        if !ok { throw CleanError("verification copy invalid, file left unchanged") }
        data = patched
        removed = found.filter { !left.contains($0) }
        if producerChanged && !removed.contains("encoding software") { removed.append("encoding software") }
        if xmpChanged { removed.append("XMP metadata") }
    } else if found.isEmpty {
        return PDFClean(removed: [], warning: nil)
    }

    // 3. campi compressi dentro il file: serve la riscrittura completa, solo se non appesantisce
    var warning: String?
    let left: [String] = autoreleasepool { PDFDocument(data: data).map(pdfFieldsPresent) ?? [] }
    if !left.isEmpty {
        let rewritten: Data? = autoreleasepool {
            guard let doc = PDFDocument(data: data) else { return nil }
            let attrs = doc.documentAttributes ?? [:]
            var keep: [AnyHashable: Any] = [:]
            for key in [PDFDocumentAttribute.creationDateAttribute, .modificationDateAttribute] {
                if let v = attrs[key.rawValue] ?? attrs[AnyHashable(key)] { keep[key.rawValue] = v }
            }
            doc.documentAttributes = keep
            guard let out = doc.dataRepresentation() else { return nil }
            var ob = [UInt8](out)
            _ = blankProducer(&ob)
            _ = blankXMP(&ob)
            return Data(ob)
        }
        let limit = max(original.count + original.count / 10, original.count + 262_144)
        if let r = rewritten, r.count <= limit {
            let ok: Bool = autoreleasepool {
                guard let check = PDFDocument(data: r) else { return false }
                return check.pageCount == pageTotal
            }
            if ok {
                data = r
                for l in left where !removed.contains(l) { removed.append(l) }
            }
        } else if let r = rewritten {
            warning = "kept in PDF: " + left.joined(separator: ", ")
                + " (stored compressed; removing it means rewriting the whole file, which would grow it from "
                + megabytes(original.count) + " to " + megabytes(r.count) + ")"
        } else {
            warning = "kept in PDF: " + left.joined(separator: ", ") + " (could not rewrite the file)"
        }
    }

    if data == original { return PDFClean(removed: [], warning: warning) }
    do { try data.write(to: URL(fileURLWithPath: tmp)) } catch { throw CleanError(permissionHint) }
    try overwriteInPlace(path, with: tmp)
    return PDFClean(removed: removed, warning: warning)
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
                if !r.isEmpty { notes.append("removed from document: " + r.joined(separator: ", ")) }
            } catch { errors.append("document info: \(error)") }
        } else if ext == "pdf" {
            do {
                let r = try cleanPDF(path)
                if !r.removed.isEmpty { notes.append("removed from PDF: " + r.removed.joined(separator: ", ")) }
                if let w = r.warning { notes.append(w) }
            } catch { errors.append("document info: \(error)") }
        }
    }
    do {
        let r = try cleanAttrs(path)
        if !r.isEmpty { notes.append("removed: " + r.joined(separator: ", ")) }
    } catch { errors.append("\(error)") }
    if !notes.isEmpty && !isSymlink(path) { refreshIndex(path) }
    if !errors.isEmpty { return CleanResult(path: path, outcome: .failed, detail: (errors + notes).joined(separator: "; ")) }
    if !notes.isEmpty { return CleanResult(path: path, outcome: .ok, detail: notes.joined(separator: "; ")) }
    return CleanResult(path: path, outcome: .empty, detail: "nothing to remove")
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
    let worker = DispatchQueue(label: "remove.web.metadata.worker")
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
        appMenu.addItem(withTitle: "About Remove Web Metadata", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Remove Web Metadata", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Remove Web Metadata", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Choose Files…", action: #selector(pickFiles), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Choose Folder…", action: #selector(pickFolder), keyEquivalent: "O")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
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
        window.title = "Remove Web Metadata"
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

        dropLabel = label("Drop files or folders here", size: 20, color: cFG, weight: .medium)
        dropLabel.alignment = .center
        let sub = label("where from, quarantine, download date, Office and PDF info", size: 12, color: cMuted)
        sub.alignment = .center
        dropBox.addSubview(dropLabel)
        dropBox.addSubview(sub)

        let bFiles = button("Choose Files…", #selector(pickFiles))
        let bFolder = button("Choose Folder…", #selector(pickFolder))
        let bClear = button("Clear List", #selector(clearLog))
        [bFiles, bFolder, bClear].forEach { root.addSubview($0) }

        status = label("Ready", size: 12, color: cMuted)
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
        p.title = "Choose the files to clean"
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.beginSheetModal(for: window) { r in
            if r == .OK { self.enqueue(p.urls.map { $0.path }) }
        }
    }

    @objc func pickFolder() {
        let p = NSOpenPanel()
        p.title = "Choose the folder to clean"
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.beginSheetModal(for: window) { r in
            if r == .OK { self.enqueue(p.urls.map { $0.path }) }
        }
    }

    @objc func clearLog() {
        log.textStorage?.setAttributedString(NSAttributedString(string: ""))
        if pending == 0 { counts = (0, 0, 0); setStatus("Ready", cMuted) }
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
        setStatus("Cleaning…", cMuted)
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
                        self.setStatus("Cleaning… \(self.counts.ok + self.counts.empty + self.counts.failed) items checked", cMuted)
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
        setStatus("\(c.ok) cleaned, \(c.empty) already clean, \(c.failed) errors", c.failed > 0 ? cRed : cGreen)
        NSSound(named: c.failed > 0 ? "Basso" : "Glass")?.play()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
