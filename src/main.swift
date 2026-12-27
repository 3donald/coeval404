// Excel to CSV: turns .xlsx workbooks into CSV files, one per sheet.
// Pictures are never read from the file, so very heavy workbooks are fine.
import Cocoa

// MARK: - Reading the workbook

struct ConvertError: Error { let text: String }

/// Reads single parts of the .xlsx (a zip archive) with the system unzip.
func unzipRun(_ arguments: [String]) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    p.arguments = arguments
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return Data() }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return d
}

final class SAX: NSObject, XMLParserDelegate {
    var onStart: (String, [String: String]) -> Void = { _, _ in }
    var onEnd: (String, String) -> Void = { _, _ in }
    private var text = ""

    /// Returns false when the XML is damaged.
    func run(_ data: Data) -> Bool {
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        p.delegate = self
        return p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        text = ""
        onStart(e, attributes)
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ parser: XMLParser, foundCDATA d: Data) { text += String(data: d, encoding: .utf8) ?? "" }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        onEnd(e, text)
        text = ""
    }
}

enum NumberKind { case plain, date, time, percent, padded(Int) }

func numberKind(id: Int, code: String?) -> NumberKind {
    guard let code = code else {
        switch id {
        case 9, 10: return .percent
        case 14...17, 22, 27...31, 36, 50...54, 57, 58: return .date
        case 18...21, 32...35, 45...47, 55, 56: return .time
        default: return .plain
        }
    }
    var c = code.components(separatedBy: ";")[0]
    if let r = c.range(of: "^0{2,}$", options: .regularExpression), !r.isEmpty { return .padded(c.count) }
    let elapsed = c.range(of: "\\[(h+|m+|s+)\\]", options: [.regularExpression, .caseInsensitive]) != nil
    for junk in ["\"[^\"]*\"", "\\\\.", "_.", "\\*.", "\\[[^\\]]*\\]"] {
        c = c.replacingOccurrences(of: junk, with: "", options: .regularExpression)
    }
    c = c.lowercased()
    if elapsed { return .time }
    if c.contains("general") { return .plain }
    if c.contains("y") || c.contains("d") { return .date }
    if c.contains("h") || c.contains("s") { return .time }
    if c.contains("m") { return .date }
    if c.contains("%") { return .percent }
    return .plain
}

func decodeEscapes(_ s: String) -> String {
    guard s.contains("_x"), let re = try? NSRegularExpression(pattern: "_x([0-9A-Fa-f]{4})_") else { return s }
    let ns = s as NSString
    var out = "", last = 0
    for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
        out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
        if let v = UInt32(ns.substring(with: m.range(at: 1)), radix: 16), let u = Unicode.Scalar(v) { out += v == 13 ? "" : String(u) }
        last = m.range.location + m.range.length
    }
    return out + ns.substring(from: last)
}

func plainNumber(_ v: Double) -> String {
    if v == v.rounded(), abs(v) < 1e15 { return String(format: "%.0f", v == 0 ? 0 : v) }
    return String(format: "%.15g", v)
}

let dayFormat: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

func clock(_ seconds: Int) -> String {
    let h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60
    return s == 0 ? String(format: "%02d:%02d", h, m) : String(format: "%02d:%02d:%02d", h, m, s)
}

func formatNumber(_ raw: String, _ kind: NumberKind, base1904: Bool) -> String {
    guard let v = Double(raw), v.isFinite else { return raw }
    switch kind {
    case .plain: return plainNumber(v)
    case .percent: return plainNumber(Double(String(format: "%.10g", v * 100)) ?? v * 100) + "%"
    case .padded(let n):
        guard v >= 0, v == v.rounded(), v < 1e15 else { return plainNumber(v) }
        let s = plainNumber(v)
        return String(repeating: "0", count: max(0, n - s.count)) + s
    case .time:
        return v < 0 ? plainNumber(v) : clock(Int((v * 86400).rounded()))
    case .date:
        guard v >= 0, v < 2958466 else { return plainNumber(v) }
        let total = Int((v * 86400).rounded())
        var day = total / 86400
        let rest = total % 86400
        if base1904 { day += 1462 } else if day < 60 { day += 1 }
        let d = dayFormat.string(from: Date(timeIntervalSince1970: Double(day - 25569) * 86400))
        return rest == 0 ? d : d + " " + clock(rest)
    }
}

struct SheetResult { let name: String; let file: URL; let rows: Int; let columns: Int }
struct BookResult { var sheets: [SheetResult] = []; var pictures = 0; var place: URL }

final class Workbook {
    let path: String
    var sheets: [(name: String, part: String)] = []
    var strings: [String] = []
    var kinds: [NumberKind] = []
    var base1904 = false
    var pictures = 0

    func part(_ name: String) -> Data { unzipRun(["-p", path, name]) }

    init(_ url: URL) throws {
        path = url.path
        guard let h = try? FileHandle(forReadingFrom: url) else { throw ConvertError(text: "macOS did not allow reading this file") }
        let head = [UInt8](h.readData(ofLength: 4))
        h.closeFile()
        if head == [0xD0, 0xCF, 0x11, 0xE0] {
            throw ConvertError(text: "Old .xls or password-protected file. Open it in Excel and save it as .xlsx without a password")
        }
        guard head.starts(with: [0x50, 0x4B]) else { throw ConvertError(text: "This is not an Excel .xlsx file") }

        let names = String(decoding: unzipRun(["-Z1", path]), as: UTF8.self).components(separatedBy: "\n")
        pictures = names.filter { $0.hasPrefix("xl/media/") && !$0.hasSuffix("/") }.count

        var ids: [(String, String)] = []
        let wb = SAX()
        wb.onStart = { e, a in
            if e == "sheet", let n = a["name"], let id = a.first(where: { $0.key.hasSuffix(":id") })?.value { ids.append((n, id)) }
            if e == "workbookPr", let d = a["date1904"], d == "1" || d == "true" { self.base1904 = true }
        }
        let wbData = part("xl/workbook.xml")
        guard !wbData.isEmpty, wb.run(wbData) else { throw ConvertError(text: "The file is damaged or incomplete") }

        var target: [String: String] = [:]
        let rel = SAX()
        rel.onStart = { e, a in
            guard e == "Relationship", let id = a["Id"], let t = a["Target"], (a["Type"] ?? "").hasSuffix("/worksheet") else { return }
            target[id] = t.hasPrefix("/") ? String(t.dropFirst()) : "xl/" + t
        }
        _ = rel.run(part("xl/_rels/workbook.xml.rels"))
        sheets = ids.compactMap { n, id in target[id].map { (n, $0) } }
        if sheets.isEmpty { throw ConvertError(text: "No sheets with cells found in this file") }

        if names.contains("xl/sharedStrings.xml") {
            var cur = "", phonetic = 0
            let ss = SAX()
            ss.onStart = { e, _ in if e == "si" { cur = "" } else if e == "rPh" { phonetic += 1 } }
            ss.onEnd = { e, t in
                if e == "t", phonetic == 0 { cur += t }
                else if e == "rPh" { phonetic -= 1 }
                else if e == "si" { self.strings.append(decodeEscapes(cur)) }
            }
            guard ss.run(part("xl/sharedStrings.xml")) else { throw ConvertError(text: "The texts inside the file are damaged") }
        }

        var codes: [Int: String] = [:], inXfs = false
        let st = SAX()
        st.onStart = { e, a in
            if e == "numFmt", let id = Int(a["numFmtId"] ?? ""), let c = a["formatCode"] { codes[id] = c }
            if e == "cellXfs" { inXfs = true }
            if e == "xf", inXfs { let id = Int(a["numFmtId"] ?? "0") ?? 0; self.kinds.append(numberKind(id: id, code: codes[id])) }
        }
        st.onEnd = { e, _ in if e == "cellXfs" { inXfs = false } }
        let stData = part("xl/styles.xml")
        if !stData.isEmpty { _ = st.run(stData) }
    }

    /// All rows of a sheet, empty ones included, without the empty tail.
    func rows(_ partName: String) throws -> [[String]] {
        var out: [[String]] = [], row: [String] = []
        var rowIndex = 0, col = -1
        var type = "", style = 0, value = "", formula = "", inline = "", picture = false, hasValue = false, phonetic = 0
        func flush() {
            while row.last == "" { row.removeLast() }
            if !row.isEmpty {
                while out.count < rowIndex - 1 { out.append([]) }
                out.append(row)
            }
            row = []
        }
        let sax = SAX()
        sax.onStart = { e, a in
            switch e {
            case "row":
                rowIndex = Int(a["r"] ?? "") ?? rowIndex + 1
                col = -1
                row = []
            case "c":
                var c = 0
                for u in (a["r"] ?? "").unicodeScalars where u.value >= 65 && u.value <= 90 { c = c * 26 + Int(u.value) - 64 }
                col = c > 0 ? c - 1 : col + 1
                type = a["t"] ?? "n"
                style = Int(a["s"] ?? "0") ?? 0
                picture = a["vm"] != nil
                value = ""; formula = ""; inline = ""; hasValue = false; phonetic = 0
            case "rPh": phonetic += 1
            default: break
            }
        }
        sax.onEnd = { e, t in
            switch e {
            case "v": value = t; hasValue = !t.isEmpty || type == "str"
            case "f": formula = t
            case "t": if phonetic == 0 { inline += t }
            case "rPh": phonetic -= 1
            case "c":
                var s = ""
                switch type {
                case "s": if let i = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), i >= 0, i < self.strings.count { s = self.strings[i] }
                case "inlineStr": s = decodeEscapes(inline)
                case "str": s = decodeEscapes(value)
                case "b": s = value == "1" ? "TRUE" : value.isEmpty ? "" : "FALSE"
                case "e": s = picture ? "" : value
                case "d": s = value
                default: if !value.isEmpty { s = formatNumber(value, style < self.kinds.count ? self.kinds[style] : .plain, base1904: self.base1904) }
                }
                if !hasValue, !formula.isEmpty { s = "=" + formula }
                if !s.isEmpty {
                    while row.count < col { row.append("") }
                    if row.count == col { row.append(s) } else { row[col] = s }
                }
            case "row": flush()
            default: break
            }
        }
        let d = part(partName)
        guard !d.isEmpty, sax.run(d) else { throw ConvertError(text: "One of the sheets is damaged") }
        return out
    }
}

// MARK: - Writing the CSV

func csvText(_ rows: [[String]], _ sep: String) -> String {
    let width = rows.map { $0.count }.max() ?? 0
    var out = "\u{FEFF}"
    for r in rows {
        for i in 0..<width {
            if i > 0 { out += sep }
            let v = i < r.count ? r[i] : ""
            let quote = v.unicodeScalars.contains { $0 == "\"" || $0 == "\n" || $0 == "\r" || $0 == "," || $0 == ";" || $0 == "\t" }
                || v.hasPrefix(" ") || v.hasSuffix(" ")
            out += quote ? "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : v
        }
        out += "\r\n"
    }
    return out
}

func freeURL(_ dir: URL, _ base: String, _ ext: String) -> URL {
    var n = 1
    while true {
        let u = dir.appendingPathComponent((n == 1 ? base : "\(base) \(n)") + ext)
        if !FileManager.default.fileExists(atPath: u.path) { return u }
        n += 1
    }
}

/// One sheet: "Name.csv". More sheets: folder "Name CSV" with a file for each. Nothing is ever overwritten.
func convert(_ url: URL, into dir: URL, sep: String, progress: (String) -> Void = { _ in }) throws -> BookResult {
    let book = try Workbook(url)
    let base = url.deletingPathExtension().lastPathComponent
    var tables: [(String, [[String]])] = []
    for s in book.sheets {
        progress(s.name)
        let r = try book.rows(s.part)
        if !r.isEmpty { tables.append((s.name, r)) }
    }
    if tables.isEmpty { throw ConvertError(text: "All the sheets are empty") }
    var res = BookResult(place: dir)
    res.pictures = book.pictures
    var folder = dir
    if tables.count > 1 {
        folder = freeURL(dir, base + " CSV", "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        res.place = folder
    }
    for (name, rows) in tables {
        let clean = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        let u = freeURL(folder, tables.count > 1 ? (clean.isEmpty ? "Sheet" : clean) : base, ".csv")
        try Data(csvText(rows, sep).utf8).write(to: u, options: .atomic)
        if tables.count == 1 { res.place = u }
        res.sheets.append(SheetResult(name: name, file: u, rows: rows.count, columns: rows.map { $0.count }.max() ?? 0))
    }
    return res
}

// MARK: - Command line mode (used only by the automatic tests)

let args = CommandLine.arguments
if args.count >= 5, args[1] == "--convert" {
    do {
        let r = try convert(URL(fileURLWithPath: args[2]), into: URL(fileURLWithPath: args[3]), sep: args[4])
        for s in r.sheets { print("OK \(s.file.lastPathComponent) \(s.rows)x\(s.columns)") }
        print("PICTURES \(r.pictures)")
        exit(0)
    } catch { print("ERROR \((error as? ConvertError)?.text ?? error.localizedDescription)"); exit(1) }
}

// MARK: - Interface

func hex(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}
let cBG = hex(0x1C1C1E), cPanel = hex(0x2C2C2E), cFG = hex(0xF2F2F7), cMuted = hex(0x8E8E93)
let cAccent = hex(0x0A84FF), cBorder = hex(0x636366), cRed = hex(0xFF6B6B), cGreen = hex(0x5FD38D)
let excelTypes = ["xlsx", "xlsm", "xltx", "xltm", "xls"]

func makeLabel(_ s: String, size: CGFloat = 12, color: NSColor = cMuted) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = NSFont.systemFont(ofSize: size)
    l.textColor = color
    l.lineBreakMode = .byTruncatingMiddle
    return l
}

final class DropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onClick: (() -> Void)?
    var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12)
        (highlighted ? cPanel : cBG).setFill()
        p.fill()
        p.lineWidth = 2
        p.setLineDash([7, 5], count: 2, phase: 0)
        (highlighted ? cAccent : cBorder).setStroke()
        p.stroke()
        let ps = NSMutableParagraphStyle()
        ps.alignment = .center
        let mid = bounds.midY
        NSAttributedString(string: "Drop Excel files here", attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: cFG, .paragraphStyle: ps])
            .draw(in: NSRect(x: 16, y: mid - 2, width: bounds.width - 32, height: 28))
        NSAttributedString(string: "or click to choose them · pictures are left out, the original stays as it is", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: cMuted, .paragraphStyle: ps])
            .draw(in: NSRect(x: 16, y: mid - 26, width: bounds.width - 32, height: 18))
    }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        let o = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return o.filter { excelTypes.contains($0.pathExtension.lowercased()) }
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        if urls(s).isEmpty { return [] }
        highlighted = true
        return .copy
    }
    override func draggingExited(_ s: NSDraggingInfo?) { highlighted = false }
    override func draggingEnded(_ s: NSDraggingInfo) { highlighted = false }
    override func prepareForDragOperation(_ s: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let u = urls(s)
        if u.isEmpty { return false }
        onDrop?(u)
        return true
    }
    override func mouseUp(with event: NSEvent) { onClick?() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var drop: DropView!
    var sepSeg: NSSegmentedControl!
    var log: NSTextView!
    var status: NSTextField!
    var spinner: NSProgressIndicator!
    var showButton: NSButton!
    let worker = DispatchQueue(label: "excel.to.csv.worker", qos: .userInitiated)
    var queue: [URL] = []
    var busy = false, ready = false
    var done = 0, failed = 0
    var places: [URL] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        buildWindow()
        ready = true
        if queue.isEmpty { queue = CommandLine.arguments.dropFirst().filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) } }
        NSApp.activate(ignoringOtherApps: true)
        start()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        add(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(), fileItem = NSMenuItem()
        main.addItem(appItem)
        main.addItem(fileItem)
        let a = NSMenu()
        a.addItem(withTitle: "About Excel to CSV", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        a.addItem(.separator())
        a.addItem(withTitle: "Hide Excel to CSV", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        a.addItem(.separator())
        a.addItem(withTitle: "Quit Excel to CSV", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = a
        let f = NSMenu(title: "File")
        f.addItem(withTitle: "Open Excel…", action: #selector(pick), keyEquivalent: "o")
        f.addItem(.separator())
        f.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = f
        NSApp.mainMenu = main
    }

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 500),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Excel to CSV"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = cBG
        window.minSize = NSSize(width: 540, height: 400)
        window.center()
        let root = NSView()
        window.contentView = root

        drop = DropView(frame: .zero)
        drop.onDrop = { [weak self] u in self?.add(u) }
        drop.onClick = { [weak self] in self?.pick() }

        sepSeg = NSSegmentedControl(labels: ["Comma ,", "Semicolon ;"], trackingMode: .selectOne, target: nil, action: nil)
        sepSeg.selectedSegment = UserDefaults.standard.integer(forKey: "separator") == 1 ? 1 : 0
        let options = NSStackView(views: [makeLabel("Separator"), sepSeg, makeLabel("Comma for websites, semicolon for Excel in Italian")])
        options.spacing = 10

        let scroll = NSTextView.scrollableTextView()
        log = scroll.documentView as? NSTextView
        log.isEditable = false
        log.drawsBackground = true
        log.backgroundColor = cPanel
        log.textContainerInset = NSSize(width: 12, height: 12)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10

        status = makeLabel("Ready")
        status.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        status.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        showButton = NSButton(title: "Show in Finder", target: self, action: #selector(show))
        showButton.isEnabled = false
        let bottom = NSStackView(views: [spinner, status, showButton])
        bottom.spacing = 10

        for v in [drop!, options, scroll, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m: CGFloat = 16
        NSLayoutConstraint.activate([
            drop.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            drop.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            drop.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            drop.heightAnchor.constraint(equalToConstant: 130),
            options.topAnchor.constraint(equalTo: drop.bottomAnchor, constant: 12),
            options.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            options.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            scroll.topAnchor.constraint(equalTo: options.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -12),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
        ])
        window.makeKeyAndOrderFront(nil)
    }

    func write(_ s: String, _ color: NSColor, bold: Bool = false) {
        log.textStorage?.append(NSAttributedString(string: s + "\n", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: bold ? .semibold : .regular), .foregroundColor: color]))
        log.scrollToEndOfDocument(nil)
    }

    @objc func pick() {
        let p = NSOpenPanel()
        p.allowedFileTypes = excelTypes
        p.allowsMultipleSelection = true
        p.beginSheetModal(for: window) { r in if r == .OK { self.add(p.urls) } }
    }
    @objc func show() { NSWorkspace.shared.activateFileViewerSelecting(places) }

    func add(_ u: [URL]) { queue += u; if ready { start() } }

    func start() {
        if busy || queue.isEmpty { return }
        busy = true
        done = 0; failed = 0; places = []
        showButton.isEnabled = false
        spinner.startAnimation(nil)
        next()
    }

    func next() {
        guard !queue.isEmpty else { finish(); return }
        let url = queue.removeFirst()
        status.textColor = cFG
        status.stringValue = "Reading \(url.lastPathComponent)…"
        let dir = url.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: dir.path) { run(url, dir); return }
        let p = NSOpenPanel()
        p.message = "The folder of \(url.lastPathComponent) is locked. Choose where to save the CSV."
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.beginSheetModal(for: window) { r in
            if r == .OK, let d = p.url { self.run(url, d) } else { self.fail(url, "No folder chosen"); self.next() }
        }
    }

    func fail(_ url: URL, _ text: String) {
        failed += 1
        write(url.lastPathComponent, cFG, bold: true)
        write(text + "\n", cRed)
    }

    func run(_ url: URL, _ dir: URL) {
        let sep = sepSeg.selectedSegment == 1 ? ";" : ","
        UserDefaults.standard.set(sepSeg.selectedSegment, forKey: "separator")
        worker.async {
            let r = Result { try convert(url, into: dir, sep: sep) { s in
                DispatchQueue.main.async { self.status.stringValue = "\(url.lastPathComponent): \(s)…" }
            } }
            DispatchQueue.main.async {
                switch r {
                case .success(let b):
                    self.done += 1
                    self.places.append(b.place)
                    self.write(url.lastPathComponent, cFG, bold: true)
                    for s in b.sheets { self.write("\(s.file.lastPathComponent)   \(s.rows) rows, \(s.columns) columns", cGreen) }
                    self.write(b.pictures == 1 ? "1 picture left out\n" : "\(b.pictures) pictures left out\n", cMuted)
                case .failure(let e):
                    self.fail(url, (e as? ConvertError)?.text ?? e.localizedDescription)
                }
                self.next()
            }
        }
    }

    func finish() {
        busy = false
        spinner.stopAnimation(nil)
        showButton.isEnabled = !places.isEmpty
        status.stringValue = "\(done) converted" + (failed > 0 ? ", \(failed) not converted" : "")
        status.textColor = failed > 0 ? cRed : cGreen
        NSSound(named: failed > 0 ? "Basso" : "Glass")?.play()
        if !queue.isEmpty { start() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
