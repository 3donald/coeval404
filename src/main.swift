// PDF Image Export
// Native macOS app (10.15+). Drop a PDF in the window and export either
// the photos embedded in it (full pixel size, JPG, sRGB, 72 dpi) or the
// pages / spreads as they look, with text and graphics on top.

import Cocoa
import ImageIO
import CoreGraphics

// MARK: - Small helpers

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func pdfName(_ obj: CGPDFObjectRef) -> String? {
    var p: UnsafePointer<Int8>?
    if CGPDFObjectGetValue(obj, .name, &p), let p = p { return String(cString: p) }
    return nil
}

func streamData(_ s: CGPDFStreamRef) -> (Data, Int)? {
    var f = CGPDFDataFormat.raw
    guard let d = CGPDFStreamCopyData(s, &f) else { return nil }
    return (d as Data, Int(f.rawValue)) // 0 raw, 1 JPEG, 2 JPEG 2000
}

func dictInt(_ d: CGPDFDictionaryRef, _ key: String) -> Int {
    var v: CGPDFInteger = 0
    if CGPDFDictionaryGetInteger(d, key, &v) { return Int(v) }
    return 0
}

func dictEntries(_ d: CGPDFDictionaryRef) -> [(String, CGPDFObjectRef)] {
    var entries: [(String, CGPDFObjectRef)] = []
    CGPDFDictionaryApplyBlock(d, { k, o, _ in
        entries.append((String(cString: k), o))
        return true
    }, nil)
    return entries
}

func nameToken(_ s: String) -> String {
    var out = "/"
    for b in s.utf8 {
        let c = Character(UnicodeScalar(b))
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || c == "-" || c == "_" || c == "." || c == "+" {
            out.append(c)
        } else {
            out += String(format: "#%02X", b)
        }
    }
    return out
}

func slug(_ s: String) -> String {
    var out = ""
    var dash = false
    for ch in s.lowercased().unicodeScalars {
        if CharacterSet.alphanumerics.contains(ch) && ch.isASCII {
            out.unicodeScalars.append(ch)
            dash = false
        } else if !dash && !out.isEmpty {
            out.append("-")
            dash = true
        }
    }
    while out.hasSuffix("-") { out.removeLast() }
    return out.isEmpty ? "pdf" : out
}

func contentKey(_ data: Data, _ w: Int, _ h: Int) -> String {
    var hash: UInt64 = 1469598103934665603
    func eat(_ slice: Data) {
        for b in slice { hash = (hash ^ UInt64(b)) &* 1099511628211 }
    }
    eat(data.prefix(4096))
    eat(data.suffix(4096))
    return "\(w)x\(h)-\(data.count)-\(hash)"
}

// MARK: - Colour space info

struct CSInfo {
    let n: Int
    let label: String
    let srgb: Bool
}

func csInfo(_ obj: CGPDFObjectRef?, _ csRes: CGPDFDictionaryRef?, _ depth: Int = 0) -> CSInfo? {
    guard let obj = obj, depth < 6 else { return nil }
    if let name = pdfName(obj) {
        switch name {
        case "DeviceRGB": return CSInfo(n: 3, label: "RGB", srgb: true)
        case "DeviceGray": return CSInfo(n: 1, label: "Gray", srgb: false)
        case "DeviceCMYK": return CSInfo(n: 4, label: "CMYK", srgb: false)
        default:
            var o: CGPDFObjectRef?
            if let r = csRes, CGPDFDictionaryGetObject(r, name, &o) { return csInfo(o, csRes, depth + 1) }
            return nil
        }
    }
    var arr: CGPDFArrayRef?
    guard CGPDFObjectGetValue(obj, .array, &arr), let a = arr, CGPDFArrayGetCount(a) > 0 else { return nil }
    var np: UnsafePointer<Int8>?
    guard CGPDFArrayGetName(a, 0, &np), let p = np else { return nil }
    switch String(cString: p) {
    case "ICCBased":
        var st: CGPDFStreamRef?
        guard CGPDFArrayGetStream(a, 1, &st), let s = st, let sd = CGPDFStreamGetDictionary(s) else { return nil }
        let n = dictInt(sd, "N")
        if n == 3 {
            let isS = streamData(s)?.0.range(of: Data("sRGB".utf8)) != nil
            return CSInfo(n: 3, label: isS ? "sRGB" : "RGB", srgb: isS)
        }
        return CSInfo(n: n, label: n == 4 ? "CMYK" : "Gray", srgb: false)
    case "Indexed": return CSInfo(n: 1, label: "Indexed", srgb: false)
    case "CalRGB": return CSInfo(n: 3, label: "RGB", srgb: false)
    case "CalGray": return CSInfo(n: 1, label: "Gray", srgb: false)
    case "Lab": return CSInfo(n: 3, label: "Lab", srgb: false)
    case "Separation": return CSInfo(n: 1, label: "Spot", srgb: false)
    case "DeviceN":
        var names: CGPDFArrayRef?
        let n = (CGPDFArrayGetArray(a, 1, &names) && names != nil) ? CGPDFArrayGetCount(names!) : 1
        return CSInfo(n: n, label: "Spot", srgb: false)
    default: return nil
    }
}

// MARK: - Mini PDF (one image on one page, drawn by the system PDF engine,
// so colours, Decode arrays and odd colour spaces come out as in Preview)

final class MiniPDF {
    var objects: [Data] = []
    var cmykProfileObject = 0

    func reserve() -> Int { objects.append(Data()); return objects.count }
    func set(_ n: Int, _ body: Data) { objects[n - 1] = body }
    func add(_ body: Data) -> Int { objects.append(body); return objects.count }

    func build() -> Data {
        var out = Data("%PDF-1.7\n".utf8)
        var offsets: [Int] = []
        for (i, o) in objects.enumerated() {
            offsets.append(out.count)
            out.append(Data("\(i + 1) 0 obj\n".utf8))
            out.append(o)
            out.append(Data("\nendobj\n".utf8))
        }
        let xref = out.count
        var x = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for off in offsets { x += String(format: "%010d 00000 n \n", off) }
        x += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        out.append(Data(x.utf8))
        return out
    }
}

let streamSkipKeys: Set<String> = ["Length", "Filter", "DecodeParms", "F", "FFilter", "FDecodeParms", "DL"]

func serStream(_ s: CGPDFStreamRef, _ pdf: MiniPDF, _ depth: Int) -> Int? {
    guard let d = CGPDFStreamGetDictionary(s), let (data, fmt) = streamData(s) else { return nil }
    var parts: [String] = []
    for (k, o) in dictEntries(d) where !streamSkipKeys.contains(k) {
        guard let v = ser(o, pdf, depth + 1) else { return nil }
        parts.append("\(nameToken(k)) \(v)")
    }
    if fmt == 1 { parts.append("/Filter /DCTDecode") }
    if fmt == 2 { parts.append("/Filter /JPXDecode") }
    parts.append("/Length \(data.count)")
    var body = Data(("<< " + parts.joined(separator: " ") + " >>\nstream\n").utf8)
    body.append(data)
    body.append(Data("\nendstream".utf8))
    return pdf.add(body)
}

func ser(_ obj: CGPDFObjectRef, _ pdf: MiniPDF, _ depth: Int) -> String? {
    guard depth < 14 else { return nil }
    switch CGPDFObjectGetType(obj) {
    case .null:
        return "null"
    case .boolean:
        var b: CGPDFBoolean = 0
        CGPDFObjectGetValue(obj, .boolean, &b)
        return b != 0 ? "true" : "false"
    case .integer:
        var i: CGPDFInteger = 0
        CGPDFObjectGetValue(obj, .integer, &i)
        return "\(i)"
    case .real:
        var r: CGPDFReal = 0
        CGPDFObjectGetValue(obj, .real, &r)
        return String(format: "%.6f", Double(r))
    case .name:
        guard let n = pdfName(obj) else { return nil }
        return nameToken(n)
    case .string:
        var sr: CGPDFStringRef?
        guard CGPDFObjectGetValue(obj, .string, &sr), let s = sr else { return nil }
        let len = CGPDFStringGetLength(s)
        var hex = "<"
        if len > 0, let bp = CGPDFStringGetBytePtr(s) {
            for i in 0..<len { hex += String(format: "%02X", bp[i]) }
        }
        return hex + ">"
    case .array:
        var ar: CGPDFArrayRef?
        guard CGPDFObjectGetValue(obj, .array, &ar), let a = ar else { return nil }
        var parts: [String] = []
        for i in 0..<CGPDFArrayGetCount(a) {
            var o: CGPDFObjectRef?
            guard CGPDFArrayGetObject(a, i, &o), let e = o, let v = ser(e, pdf, depth + 1) else { return nil }
            parts.append(v)
        }
        return "[" + parts.joined(separator: " ") + "]"
    case .dictionary:
        var dr: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(obj, .dictionary, &dr), let d = dr else { return nil }
        var parts: [String] = []
        for (k, o) in dictEntries(d) {
            guard let v = ser(o, pdf, depth + 1) else { return nil }
            parts.append("\(nameToken(k)) \(v)")
        }
        return "<< " + parts.joined(separator: " ") + " >>"
    case .stream:
        var st: CGPDFStreamRef?
        guard CGPDFObjectGetValue(obj, .stream, &st), let s = st, let n = serStream(s, pdf, depth + 1) else { return nil }
        return "\(n) 0 R"
    @unknown default:
        return nil
    }
}

/// Colour space of the image, written for the mini PDF. Plain DeviceCMYK
/// uses the PDF output intent profile when the document has one.
func serCS(_ obj: CGPDFObjectRef, _ csRes: CGPDFDictionaryRef?, _ pdf: MiniPDF, _ cmykProfile: Data?, _ depth: Int = 0) -> String? {
    guard depth < 6 else { return nil }
    if let name = pdfName(obj) {
        switch name {
        case "DeviceRGB", "DeviceGray": return "/" + name
        case "DeviceCMYK":
            guard let prof = cmykProfile else { return "/DeviceCMYK" }
            if pdf.cmykProfileObject == 0 {
                var body = Data("<< /N 4 /Length \(prof.count) >>\nstream\n".utf8)
                body.append(prof)
                body.append(Data("\nendstream".utf8))
                pdf.cmykProfileObject = pdf.add(body)
            }
            return "[/ICCBased \(pdf.cmykProfileObject) 0 R]"
        case "Pattern": return nil
        default:
            var o: CGPDFObjectRef?
            if let r = csRes, CGPDFDictionaryGetObject(r, name, &o), let res = o { return serCS(res, csRes, pdf, cmykProfile, depth + 1) }
            return nil
        }
    }
    var arr: CGPDFArrayRef?
    guard CGPDFObjectGetValue(obj, .array, &arr), let a = arr, CGPDFArrayGetCount(a) > 0 else { return nil }
    var np: UnsafePointer<Int8>?
    if CGPDFArrayGetName(a, 0, &np), let p = np, String(cString: p) == "Indexed", CGPDFArrayGetCount(a) >= 4 {
        var bo: CGPDFObjectRef?
        var lo: CGPDFObjectRef?
        var hival: CGPDFInteger = 0
        guard CGPDFArrayGetObject(a, 1, &bo), let b = bo, let base = serCS(b, csRes, pdf, cmykProfile, depth + 1),
              CGPDFArrayGetInteger(a, 2, &hival),
              CGPDFArrayGetObject(a, 3, &lo), let l = lo, let lookup = ser(l, pdf, 0) else { return nil }
        return "[/Indexed \(base) \(hival) \(lookup)]"
    }
    return ser(obj, pdf, 0)
}

func buildImagePDF(_ s: CGPDFStreamRef, _ csRes: CGPDFDictionaryRef?, _ data: Data, _ fmt: Int, _ cmykProfile: Data?) -> Data? {
    guard let d = CGPDFStreamGetDictionary(s) else { return nil }
    let w = dictInt(d, "Width"), h = dictInt(d, "Height"), bpc = dictInt(d, "BitsPerComponent")
    guard w > 0, h > 0 else { return nil }
    let pdf = MiniPDF()
    let cat = pdf.reserve(), pages = pdf.reserve(), page = pdf.reserve(), contents = pdf.reserve(), img = pdf.reserve()
    var dict = "<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h)"
    if bpc > 0 { dict += " /BitsPerComponent \(bpc)" }
    var co: CGPDFObjectRef?
    if CGPDFDictionaryGetObject(d, "ColorSpace", &co), let c = co {
        guard let t = serCS(c, csRes, pdf, cmykProfile) else { return nil }
        dict += " /ColorSpace \(t)"
    } else if fmt != 2 {
        return nil
    }
    var dobj: CGPDFObjectRef?
    if CGPDFDictionaryGetObject(d, "Decode", &dobj), let dd = dobj, let t = ser(dd, pdf, 0) { dict += " /Decode \(t)" }
    if fmt == 1 { dict += " /Filter /DCTDecode" }
    if fmt == 2 { dict += " /Filter /JPXDecode" }
    dict += " /Length \(data.count) >>\nstream\n"
    var body = Data(dict.utf8)
    body.append(data)
    body.append(Data("\nendstream".utf8))
    pdf.set(img, body)
    let cs = "q \(w) 0 0 \(h) 0 0 cm /Im Do Q"
    pdf.set(cat, Data("<< /Type /Catalog /Pages \(pages) 0 R >>".utf8))
    pdf.set(pages, Data("<< /Type /Pages /Kids [\(page) 0 R] /Count 1 >>".utf8))
    pdf.set(page, Data("<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(w) \(h)] /Resources << /XObject << /Im \(img) 0 R >> >> /Contents \(contents) 0 R >>".utf8))
    pdf.set(contents, Data("<< /Length \(cs.utf8.count) >>\nstream\n\(cs)\nendstream".utf8))
    return pdf.build()
}

func makeContext(_ w: Int, _ h: Int) -> CGContext? {
    guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return ctx
}

func fitSize(_ w: Int, _ h: Int, _ maxSide: Int?) -> (Int, Int) {
    guard let m = maxSide, max(w, h) > m else { return (w, h) }
    let k = Double(m) / Double(max(w, h))
    return (max(1, Int((Double(w) * k).rounded())), max(1, Int((Double(h) * k).rounded())))
}

/// Draws the one-image PDF into an sRGB bitmap, pixel for pixel (or scaled for previews).
func renderImagePDF(_ pdfData: Data, _ w: Int, _ h: Int, maxSide: Int?) -> CGContext? {
    guard let prov = CGDataProvider(data: pdfData as CFData), let doc = CGPDFDocument(prov), let page = doc.page(at: 1) else { return nil }
    let (tw, th) = fitSize(w, h, maxSide)
    guard let ctx = makeContext(tw, th) else { return nil }
    ctx.interpolationQuality = maxSide == nil ? .none : .medium
    ctx.setShouldAntialias(false)
    ctx.scaleBy(x: CGFloat(tw) / CGFloat(w), y: CGFloat(th) / CGFloat(h))
    ctx.drawPDFPage(page)
    return ctx
}

func drawImage(_ img: CGImage, maxSide: Int?) -> CGContext? {
    let (tw, th) = fitSize(img.width, img.height, maxSide)
    guard let ctx = makeContext(tw, th) else { return nil }
    ctx.interpolationQuality = maxSide == nil ? .none : .medium
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: tw, height: th))
    return ctx
}

/// Standard deviation of brightness: near zero means a flat colour box.
func brightnessSpread(_ ctx: CGContext) -> Double {
    guard let base = ctx.data else { return 255 }
    let w = ctx.width, h = ctx.height, bpr = ctx.bytesPerRow
    let p = base.bindMemory(to: UInt8.self, capacity: bpr * h)
    var sum = 0.0, sum2 = 0.0
    for y in 0..<h {
        for x in 0..<w {
            let o = y * bpr + x * 4
            let l = 0.299 * Double(p[o]) + 0.587 * Double(p[o + 1]) + 0.114 * Double(p[o + 2])
            sum += l
            sum2 += l * l
        }
    }
    let n = Double(w * h)
    let mean = sum / n
    return (max(0, sum2 / n - mean * mean)).squareRoot()
}

func writeJPEG(_ img: CGImage, to url: URL, quality: Double) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return false }
    let props: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: quality,
        kCGImagePropertyDPIWidth: 72,
        kCGImagePropertyDPIHeight: 72,
    ]
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

/// Sets 72 dpi in a JPEG header without touching the compressed picture.
func setJPEGDensity72(_ d: Data) -> Data {
    var b = [UInt8](d)
    guard b.count > 20, b[0] == 0xFF, b[1] == 0xD8 else { return d }
    if b[2] == 0xFF && b[3] == 0xE0 && b[6] == 0x4A && b[7] == 0x46 && b[8] == 0x49 && b[9] == 0x46 && b[10] == 0 {
        b[13] = 1; b[14] = 0; b[15] = 72; b[16] = 0; b[17] = 72
        return Data(b)
    }
    var i = 2
    while i + 4 <= b.count, b[i] == 0xFF {
        let m = b[i + 1]
        if m == 0xDA || m == 0xD9 { break }
        if m == 0xEE || m == 0xE0 { return d } // Adobe or late JFIF header: leave untouched
        i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
    }
    let jfif: [UInt8] = [0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x02, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00]
    b.insert(contentsOf: jfif, at: 2)
    return Data(b)
}

// MARK: - PDF source

final class Candidate {
    let page: Int
    var index = 0
    let stream: CGPDFStreamRef
    let csRes: CGPDFDictionaryRef?
    let width: Int
    let height: Int
    let label: String
    var thumb: CGImage?
    var flat = false
    var selected = true
    var reason: String?

    init(page: Int, stream: CGPDFStreamRef, csRes: CGPDFDictionaryRef?, width: Int, height: Int, label: String) {
        self.page = page; self.stream = stream; self.csRes = csRes
        self.width = width; self.height = height; self.label = label
    }

    func autoReason(minSide: Int) -> String? {
        if min(width, height) < minSide { return "small" }
        if flat { return "flat colour" }
        if max(width, height) > 6 * min(width, height) { return "strip" }
        return nil
    }
}

struct Piece {
    let page: Int
    let half: Int // 0 whole page, 1 left half, 2 right half
    let number: Int
    let span: Int
}

final class PDFSource {
    let url: URL
    let doc: CGPDFDocument
    let base: String
    var cmykProfile: Data?

    init?(url: URL) {
        guard let d = CGPDFDocument(url as CFURL) else { return nil }
        if d.isEncrypted && !d.isUnlocked { _ = d.unlockWithPassword("") }
        guard d.isUnlocked, d.numberOfPages > 0 else { return nil }
        self.url = url
        self.doc = d
        self.base = slug(url.deletingPathExtension().lastPathComponent)
        if let cat = d.catalog {
            var arr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(cat, "OutputIntents", &arr), let a = arr {
                for i in 0..<CGPDFArrayGetCount(a) {
                    var oi: CGPDFDictionaryRef?
                    var st: CGPDFStreamRef?
                    if CGPDFArrayGetDictionary(a, i, &oi), let o = oi, CGPDFDictionaryGetStream(o, "DestOutputProfile", &st), let s = st,
                       let sd = CGPDFStreamGetDictionary(s), dictInt(sd, "N") == 4, let (data, fmt) = streamData(s), fmt == 0 {
                        cmykProfile = data
                        break
                    }
                }
            }
        }
    }

    var pageCount: Int { doc.numberOfPages }

    func resources(of page: CGPDFPage) -> CGPDFDictionaryRef? {
        var d: CGPDFDictionaryRef? = page.dictionary
        var hops = 0
        while let cur = d, hops < 12 {
            var r: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(cur, "Resources", &r), let res = r { return res }
            var parent: CGPDFDictionaryRef?
            d = CGPDFDictionaryGetDictionary(cur, "Parent", &parent) ? parent : nil
            hops += 1
        }
        return nil
    }

    func walk(_ res: CGPDFDictionaryRef, depth: Int, visited: inout Set<Int>, found: (CGPDFStreamRef, CGPDFDictionaryRef?) -> Void) {
        var xo: CGPDFDictionaryRef?
        guard depth < 8, CGPDFDictionaryGetDictionary(res, "XObject", &xo), let x = xo else { return }
        var csRes: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(res, "ColorSpace", &csRes)
        var streams: [(String, CGPDFStreamRef)] = []
        for (k, o) in dictEntries(x) {
            var s: CGPDFStreamRef?
            if CGPDFObjectGetValue(o, .stream, &s), let st = s { streams.append((k, st)) }
        }
        streams.sort { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        for (_, s) in streams {
            guard let d = CGPDFStreamGetDictionary(s) else { continue }
            var sub: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(d, "Subtype", &sub), let sp = sub else { continue }
            let st = String(cString: sp)
            if st == "Image" {
                found(s, csRes)
            } else if st == "Form", !visited.contains(unsafeBitCast(s, to: Int.self)) {
                visited.insert(unsafeBitCast(s, to: Int.self))
                var fr: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(d, "Resources", &fr), let f = fr {
                    walk(f, depth: depth + 1, visited: &visited, found: found)
                }
            }
        }
    }

    /// Finds the real pictures: no masks, no 1-bit art, no tiny elements, no duplicates.
    func scan(progress: (Int, Int) -> Void) -> [Candidate] {
        var out: [Candidate] = []
        var seenStreams = Set<Int>()
        var seenContent = Set<String>()
        let total = doc.numberOfPages
        for p in 1...total {
            if let page = doc.page(at: p), let res = resources(of: page) {
                var visited = Set<Int>()
                var idx = 0
                walk(res, depth: 0, visited: &visited) { s, csRes in
                    autoreleasepool {
                        let sid = unsafeBitCast(s, to: Int.self)
                        if seenStreams.contains(sid) { return }
                        seenStreams.insert(sid)
                        guard let d = CGPDFStreamGetDictionary(s) else { return }
                        var mask: CGPDFBoolean = 0
                        if CGPDFDictionaryGetBoolean(d, "ImageMask", &mask), mask != 0 { return }
                        let w = dictInt(d, "Width"), h = dictInt(d, "Height")
                        if min(w, h) < 150 { return }
                        if dictInt(d, "BitsPerComponent") == 1 { return }
                        guard let (data, fmt) = streamData(s) else { return }
                        let key = contentKey(data, w, h)
                        if seenContent.contains(key) { return }
                        seenContent.insert(key)
                        var co: CGPDFObjectRef?
                        CGPDFDictionaryGetObject(d, "ColorSpace", &co)
                        let info = csInfo(co, csRes)
                        guard let tctx = self.preview(s, csRes, data, fmt, info, w, h), let thumb = tctx.makeImage() else { return }
                        idx += 1
                        let c = Candidate(page: p, stream: s, csRes: csRes, width: w, height: h, label: info?.label ?? (fmt == 2 ? "JPEG 2000" : "?"))
                        c.index = idx
                        c.thumb = thumb
                        c.flat = brightnessSpread(tctx) < 5
                        out.append(c)
                    }
                }
            }
            progress(p, total)
        }
        return out
    }

    func preview(_ s: CGPDFStreamRef, _ csRes: CGPDFDictionaryRef?, _ data: Data, _ fmt: Int, _ info: CSInfo?, _ w: Int, _ h: Int) -> CGContext? {
        let side = 300
        if fmt == 1, let i = info, i.n == 3 || i.n == 1, let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ]
            if let t = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary), let ctx = drawImage(t, maxSide: nil) { return ctx }
        }
        if let pdf = buildImagePDF(s, csRes, data, fmt, cmykProfile), let ctx = renderImagePDF(pdf, w, h, maxSide: side) { return ctx }
        if fmt != 0, let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return drawImage(img, maxSide: side)
        }
        return nil
    }

    func fileName(_ c: Candidate) -> String {
        String(format: "%@-p%03d-%02d.jpg", base, c.page, c.index)
    }

    /// Writes one picture. Returns "copy" (original JPEG bytes, untouched),
    /// "convert" (converted to sRGB, new JPEG) or nil when it fails.
    func export(_ c: Candidate, to url: URL, quality: Double) -> String? {
        return autoreleasepool { () -> String? in
            guard let d = CGPDFStreamGetDictionary(c.stream), let (data, fmt) = streamData(c.stream) else { return nil }
            var co: CGPDFObjectRef?
            CGPDFDictionaryGetObject(d, "ColorSpace", &co)
            let info = csInfo(co, c.csRes)
            var dobj: CGPDFObjectRef?
            let hasDecode = CGPDFDictionaryGetObject(d, "Decode", &dobj)
            if fmt == 1, let i = info, i.n == 3, i.srgb, !hasDecode,
               let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 {
                do {
                    try setJPEGDensity72(data).write(to: url)
                    return "copy"
                } catch { return nil }
            }
            if let pdf = buildImagePDF(c.stream, c.csRes, data, fmt, cmykProfile),
               let ctx = renderImagePDF(pdf, c.width, c.height, maxSide: nil), let img = ctx.makeImage() {
                return writeJPEG(img, to: url, quality: quality) ? "convert" : nil
            }
            if fmt != 0, let src = CGImageSourceCreateWithData(data as CFData, nil), let raw = CGImageSourceCreateImageAtIndex(src, 0, nil),
               let ctx = drawImage(raw, maxSide: nil), let img = ctx.makeImage() {
                return writeJPEG(img, to: url, quality: quality) ? "convert" : nil
            }
            return nil
        }
    }

    // Pages and spreads

    func pageSize(_ page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.trimBox)
        let rot = ((Int(page.rotationAngle) % 360) + 360) % 360
        return (rot == 90 || rot == 270) ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// Per page: (already a spread, safe to cut in two halves).
    /// A page much wider than the narrowest one is a spread for sure; a
    /// landscape page is taken as a spread too, but never cut in half.
    func wideFlags() -> [(noPair: Bool, split: Bool)] {
        let sizes = (1...doc.numberOfPages).map { doc.page(at: $0).map { pageSize($0) } ?? .zero }
        let minW = sizes.map { $0.width }.filter { $0 > 0 }.min() ?? 0
        return sizes.map { s in
            let split = minW > 0 && s.width > minW * 1.5
            return (split || s.width > s.height * 1.2, split)
        }
    }

    var alreadySpreads: Bool { wideFlags().contains { $0.noPair } }

    func groups(spreads: Bool) -> [[Piece]] {
        let n = doc.numberOfPages
        let wide = wideFlags()
        var g: [[Piece]] = []
        var num = 1, p = 1
        while p <= n {
            let w = wide[p - 1]
            if spreads {
                if w.noPair {
                    g.append([Piece(page: p, half: 0, number: num, span: w.split ? 2 : 1)])
                    num += w.split ? 2 : 1
                    p += 1
                } else if p > 1, p + 1 <= n, !wide[p].noPair {
                    g.append([Piece(page: p, half: 0, number: num, span: 1), Piece(page: p + 1, half: 0, number: num + 1, span: 1)])
                    num += 2
                    p += 2
                } else {
                    g.append([Piece(page: p, half: 0, number: num, span: 1)])
                    num += 1
                    p += 1
                }
            } else {
                if w.split {
                    g.append([Piece(page: p, half: 1, number: num, span: 1)])
                    g.append([Piece(page: p, half: 2, number: num + 1, span: 1)])
                    num += 2
                } else {
                    g.append([Piece(page: p, half: 0, number: num, span: 1)])
                    num += 1
                }
                p += 1
            }
        }
        return g
    }

    func groupName(_ g: [Piece], spreads: Bool) -> String {
        if !spreads { return String(format: "%@-page-%03d.jpg", base, g[0].number) }
        if g.count == 2 { return String(format: "%@-spread-%03d-%03d.jpg", base, g[0].number, g[1].number) }
        if g[0].span == 2 { return String(format: "%@-spread-%03d-%03d.jpg", base, g[0].number, g[0].number + 1) }
        return String(format: "%@-spread-%03d.jpg", base, g[0].number)
    }

    func exportGroup(_ g: [Piece], ppi: Double, to url: URL, quality: Double) -> Bool {
        return autoreleasepool { () -> Bool in
            let pages = g.compactMap { doc.page(at: $0.page) }
            guard pages.count == g.count else { return false }
            let fulls = pages.map { pageSize($0) }
            var sizes: [CGSize] = []
            for (i, f) in fulls.enumerated() { sizes.append(g[i].half == 0 ? f : CGSize(width: f.width / 2, height: f.height)) }
            let totalW = sizes.reduce(0) { $0 + $1.width }
            let maxH = sizes.map { $0.height }.max() ?? 0
            guard totalW > 0, maxH > 0 else { return false }
            var scale = CGFloat(ppi / 72)
            let limit: CGFloat = 140_000_000
            if totalW * scale * maxH * scale > limit { scale = (limit / (totalW * maxH)).squareRoot() }
            let pw = Int((totalW * scale).rounded()), ph = Int((maxH * scale).rounded())
            guard let ctx = makeContext(pw, ph) else { return false }
            ctx.interpolationQuality = .high
            var x: CGFloat = 0
            for (i, page) in pages.enumerated() {
                let sz = sizes[i]
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: x, y: maxH - sz.height)
                ctx.clip(to: CGRect(x: 0, y: 0, width: sz.width, height: sz.height))
                if g[i].half == 2 { ctx.translateBy(x: -fulls[i].width / 2, y: 0) }
                let target = CGRect(x: 0, y: 0, width: fulls[i].width, height: fulls[i].height)
                ctx.concatenate(page.getDrawingTransform(.trimBox, rect: target, rotate: 0, preserveAspectRatio: true))
                ctx.drawPDFPage(page)
                ctx.restoreGState()
                x += sz.width
            }
            guard let img = ctx.makeImage() else { return false }
            return writeJPEG(img, to: url, quality: quality)
        }
    }
}

// MARK: - Command line mode (used only by the automatic tests)

let args = CommandLine.arguments
if args.count >= 4 && args[1] == "--extract" {
    guard let src = PDFSource(url: URL(fileURLWithPath: args[2])) else { print("ERR cannot open"); exit(1) }
    let out = URL(fileURLWithPath: args[3])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let minSide = args.count > 4 ? Int(args[4]) ?? 500 : 500
    var failed = false
    for c in src.scan(progress: { _, _ in }) {
        if let r = c.autoReason(minSide: minSide) {
            print("SKIP\tp\(c.page)\t\(c.width)x\(c.height)\t\(c.label)\t\(r)")
            continue
        }
        let name = src.fileName(c)
        if let mode = src.export(c, to: out.appendingPathComponent(name), quality: 1) {
            print("EXPORT\t\(name)\t\(c.width)x\(c.height)\t\(c.label)\t\(mode)")
        } else {
            print("FAIL\t\(name)")
            failed = true
        }
    }
    exit(failed ? 1 : 0)
}
if args.count >= 6 && args[1] == "--pages" {
    guard let src = PDFSource(url: URL(fileURLWithPath: args[2])) else { print("ERR cannot open"); exit(1) }
    let out = URL(fileURLWithPath: args[3])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let spreads = args[4] == "spreads"
    var failed = false
    for g in src.groups(spreads: spreads) {
        let name = src.groupName(g, spreads: spreads)
        if src.exportGroup(g, ppi: Double(args[5]) ?? 150, to: out.appendingPathComponent(name), quality: 1) {
            print("EXPORT\t\(name)")
        } else {
            print("FAIL\t\(name)")
            failed = true
        }
    }
    exit(failed ? 1 : 0)
}
if args.count >= 3 && args[1] == "--avg" {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(s, 0, nil),
          let ctx = makeContext(32, 32) else { exit(1) }
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    guard let base = ctx.data else { exit(1) }
    let p = base.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * 32)
    var r = 0, g = 0, b = 0
    for y in 0..<32 { for x in 0..<32 { let o = y * ctx.bytesPerRow + x * 4; r += Int(p[o]); g += Int(p[o + 1]); b += Int(p[o + 2]) } }
    print("\(r / 1024) \(g / 1024) \(b / 1024)")
    exit(0)
}

// MARK: - Interface

func hex(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
}

let cBG = hex(0x1C1C1E), cPanel = hex(0x2C2C2E), cFG = hex(0xF2F2F7), cMuted = hex(0x8E8E93)
let cAccent = hex(0x0A84FF), cBorder = hex(0x636366), cRed = hex(0xFF6B6B), cGreen = hex(0x5FD38D)

func makeLabel(_ s: String, size: CGFloat = 12, color: NSColor = cMuted, bold: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    l.textColor = color
    l.lineBreakMode = .byTruncatingMiddle
    return l
}

final class DropView: NSView {
    var onDrop: ((URL) -> Void)?
    var onClick: (() -> Void)?
    var title = "Drop a PDF here" { didSet { needsDisplay = true } }
    var subtitle = "or click to choose one" { didSet { needsDisplay = true } }
    var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12)
        (highlighted ? cPanel : cBG).setFill()
        r.fill()
        (highlighted ? cAccent : cBorder).setStroke()
        r.lineWidth = 2
        r.setLineDash([6, 4], count: 2, phase: 0)
        r.stroke()
        let ps = NSMutableParagraphStyle()
        ps.alignment = .center
        ps.lineBreakMode = .byTruncatingMiddle
        let t = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: cFG, .paragraphStyle: ps])
        let s = NSAttributedString(string: subtitle, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: cMuted, .paragraphStyle: ps])
        let mid = bounds.midY
        t.draw(in: NSRect(x: 16, y: mid - 2, width: bounds.width - 32, height: 28))
        s.draw(in: NSRect(x: 16, y: mid - 26, width: bounds.width - 32, height: 18))
    }

    private func pdfURL(_ info: NSDraggingInfo) -> URL? {
        let objs = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return objs.first { $0.pathExtension.lowercased() == "pdf" }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if pdfURL(sender) == nil { return [] }
        highlighted = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        guard let u = pdfURL(sender) else { return false }
        onDrop?(u)
        return true
    }
    override func mouseUp(with event: NSEvent) { onClick?() }
}

final class ThumbView: NSView {
    var cand: Candidate? { didSet { needsDisplay = true } }
    var onToggle: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        guard let c = cand, let g = NSGraphicsContext.current?.cgContext else { return }
        let area = NSRect(x: 0, y: 22, width: bounds.width, height: bounds.height - 22)
        let bg = NSBezierPath(roundedRect: area, xRadius: 6, yRadius: 6)
        cBG.setFill()
        bg.fill()
        if let t = c.thumb {
            let k = min((area.width - 8) / CGFloat(t.width), (area.height - 8) / CGFloat(t.height))
            let w = CGFloat(t.width) * k, h = CGFloat(t.height) * k
            g.saveGState()
            g.interpolationQuality = .high
            g.draw(t, in: CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h))
            g.restoreGState()
        }
        if !c.selected {
            cBG.withAlphaComponent(0.72).setFill()
            bg.fill()
        }
        let badge = NSRect(x: area.maxX - 26, y: area.maxY - 26, width: 20, height: 20)
        let circle = NSBezierPath(ovalIn: badge)
        if c.selected {
            cAccent.setFill()
            circle.fill()
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: badge.minX + 5, y: badge.midY))
            tick.line(to: NSPoint(x: badge.minX + 9, y: badge.minY + 6))
            tick.line(to: NSPoint(x: badge.maxX - 5, y: badge.maxY - 6))
            NSColor.white.setStroke()
            tick.lineWidth = 2
            tick.stroke()
        } else {
            cBG.withAlphaComponent(0.6).setFill()
            circle.fill()
            cMuted.setStroke()
            circle.lineWidth = 1.5
            circle.stroke()
        }
        var text = "p\(c.page) · \(c.width)×\(c.height)"
        if !c.selected, let r = c.reason { text += " · \(r)" }
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: c.selected ? cFG : cMuted, .paragraphStyle: ps])
            .draw(in: NSRect(x: 2, y: 2, width: bounds.width - 4, height: 15))
    }

    override func mouseDown(with event: NSEvent) { onToggle?() }
}

final class ThumbItem: NSCollectionViewItem {
    override func loadView() { view = ThumbView(frame: NSRect(x: 0, y: 0, width: 150, height: 200)) }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSCollectionViewDataSource {
    var window: NSWindow!
    var drop: DropView!
    var modeSeg: NSSegmentedControl!
    var imageOpts: NSStackView!
    var pageOpts: NSStackView!
    var minPopup: NSPopUpButton!
    var layoutPopup: NSPopUpButton!
    var ppiPopup: NSPopUpButton!
    var qualityPopup: NSPopUpButton!
    var collection: NSCollectionView!
    var scroll: NSScrollView!
    var pagesInfo: NSTextField!
    var status: NSTextField!
    var progress: NSProgressIndicator!
    var allButton: NSButton!
    var noneButton: NSButton!
    var exportButton: NSButton!

    let worker = DispatchQueue(label: "pdf.image.export.worker", qos: .userInitiated)
    let minSides = [300, 500, 800, 1200]
    let ppis = [150.0, 300.0, 450.0]
    var source: PDFSource?
    var all: [Candidate] = []
    var busy = false
    var pendingOpen: URL?
    var ready = false

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        buildWindow()
        ready = true
        if let u = pendingOpen { pendingOpen = nil; load(u) }
        else if CommandLine.arguments.count > 1, FileManager.default.fileExists(atPath: CommandLine.arguments[1]) {
            load(URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        if let f = filenames.first(where: { $0.lowercased().hasSuffix(".pdf") }) {
            let u = URL(fileURLWithPath: f)
            if ready { load(u) } else { pendingOpen = u }
        }
        sender.reply(toOpenOrPrint: .success)
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About PDF Image Export", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide PDF Image Export", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit PDF Image Export", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open PDF…", action: #selector(pickPDF), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Export", action: #selector(runExport), keyEquivalent: "e")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        NSApp.mainMenu = main
    }

    func popup(_ titles: [String], _ selected: Int, _ action: Selector) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.addItems(withTitles: titles)
        p.selectItem(at: selected)
        p.target = self
        p.action = action
        return p
    }

    func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = 8
        s.alignment = .centerY
        s.distribution = .fill
        return s
    }

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "PDF Image Export"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = cBG
        window.minSize = NSSize(width: 860, height: 560)
        window.center()
        let root = NSView()
        window.contentView = root

        drop = DropView(frame: .zero)
        drop.onDrop = { [weak self] u in self?.load(u) }
        drop.onClick = { [weak self] in self?.pickPDF() }

        modeSeg = NSSegmentedControl(labels: ["Images", "Pages & spreads"], trackingMode: .selectOne, target: self, action: #selector(modeChanged))
        modeSeg.selectedSegment = 0
        minPopup = popup(minSides.map { "\($0) px" }, 1, #selector(optionsChanged))
        imageOpts = row([makeLabel("Untick images under"), minPopup, makeLabel("(short side)")])
        layoutPopup = popup(["Spreads, cover alone", "Single pages"], 0, #selector(optionsChanged))
        ppiPopup = popup(ppis.map { "\(Int($0)) ppi" }, 1, #selector(optionsChanged))
        pageOpts = row([makeLabel("Layout"), layoutPopup, makeLabel("Detail"), ppiPopup])
        pageOpts.isHidden = true
        qualityPopup = popup(["Maximum", "High, lighter files"], 0, #selector(optionsChanged))
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let options = row([modeSeg, imageOpts, pageOpts, spacer, makeLabel("JPG quality"), qualityPopup])
        options.spacing = 14

        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 150, height: 200)
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        collection = NSCollectionView(frame: .zero)
        collection.collectionViewLayout = layout
        collection.dataSource = self
        collection.backgroundColors = [cPanel]
        collection.register(ThumbItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("thumb"))
        scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = cPanel
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10

        pagesInfo = makeLabel("", size: 14, color: cFG)
        pagesInfo.alignment = .center
        pagesInfo.maximumNumberOfLines = 0
        pagesInfo.lineBreakMode = .byWordWrapping
        pagesInfo.isHidden = true

        status = makeLabel("Drop a PDF to start", size: 12, color: cMuted)
        status.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        status.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        progress = NSProgressIndicator()
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.isHidden = true
        allButton = NSButton(title: "Tick all", target: self, action: #selector(tickAll))
        noneButton = NSButton(title: "Untick all", target: self, action: #selector(tickNone))
        exportButton = NSButton(title: "Export", target: self, action: #selector(runExport))
        exportButton.keyEquivalent = "\r"
        exportButton.isEnabled = false
        let bottom = row([status, progress, allButton, noneButton, exportButton])
        bottom.spacing = 10

        for v in [drop!, options, scroll!, pagesInfo!, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m: CGFloat = 16
        NSLayoutConstraint.activate([
            drop.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            drop.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            drop.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            drop.heightAnchor.constraint(equalToConstant: 110),

            options.topAnchor.constraint(equalTo: drop.bottomAnchor, constant: 12),
            options.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            options.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),

            scroll.topAnchor.constraint(equalTo: options.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -12),

            pagesInfo.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            pagesInfo.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 60),
            pagesInfo.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -60),

            progress.widthAnchor.constraint(equalToConstant: 180),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
        ])
        window.makeKeyAndOrderFront(nil)
    }

    // Collection view

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { all.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("thumb"), for: indexPath)
        if let v = item.view as? ThumbView, indexPath.item < all.count {
            let c = all[indexPath.item]
            v.cand = c
            v.onToggle = { [weak self, weak v] in
                guard let s = self, !s.busy else { return }
                c.selected.toggle()
                v?.needsDisplay = true
                s.refreshStatus()
            }
        }
        return item
    }

    // State

    var imagesMode: Bool { modeSeg.selectedSegment == 0 }
    var quality: Double { qualityPopup.indexOfSelectedItem == 0 ? 1.0 : 0.9 }
    var spreads: Bool { layoutPopup.indexOfSelectedItem == 0 }

    func setStatus(_ t: String, _ c: NSColor = cMuted) {
        status.stringValue = t
        status.textColor = c
    }

    func setBusy(_ b: Bool) {
        busy = b
        progress.isHidden = !b
        if b { progress.doubleValue = 0 }
        for c in [modeSeg, minPopup, layoutPopup, ppiPopup, qualityPopup, allButton, noneButton] as [NSControl?] { c?.isEnabled = !b }
        exportButton.isEnabled = !b && source != nil
    }

    func applyAuto() {
        let side = minSides[minPopup.indexOfSelectedItem]
        for c in all {
            c.reason = c.autoReason(minSide: side)
            c.selected = c.reason == nil
        }
        collection.reloadData()
    }

    func refreshStatus() {
        guard let src = source, !busy else { return }
        if imagesMode {
            let n = all.filter { $0.selected }.count
            setStatus(all.isEmpty ? "No pictures found in this PDF" : "\(all.count) pictures found · \(n) ticked for export", cFG)
        } else {
            let g = src.groups(spreads: spreads)
            let ppi = Int(ppis[ppiPopup.indexOfSelectedItem])
            let note = src.alreadySpreads ? "This PDF is already laid out in spreads. " : ""
            pagesInfo.stringValue = spreads
                ? "\(src.pageCount) PDF pages → \(g.count) JPG files\n\(note)One picture per spread, cover alone, with text and graphics, at \(ppi) ppi."
                : "\(src.pageCount) PDF pages → \(g.count) JPG files\n\(note)One picture per single page, with text and graphics, at \(ppi) ppi."
            setStatus("Ready to export \(g.count) files", cFG)
        }
    }

    @objc func modeChanged() {
        imageOpts.isHidden = !imagesMode
        pageOpts.isHidden = imagesMode
        collection.isHidden = !imagesMode
        pagesInfo.isHidden = imagesMode
        allButton.isHidden = !imagesMode
        noneButton.isHidden = !imagesMode
        refreshStatus()
    }

    @objc func optionsChanged(_ sender: Any?) {
        if (sender as? NSPopUpButton) === minPopup { applyAuto() }
        refreshStatus()
    }

    @objc func tickAll() { for c in all { c.selected = true }; collection.reloadData(); refreshStatus() }
    @objc func tickNone() { for c in all { c.selected = false }; collection.reloadData(); refreshStatus() }

    @objc func pickPDF() {
        if busy { return }
        let p = NSOpenPanel()
        p.title = "Choose a PDF"
        p.allowedFileTypes = ["pdf"]
        p.allowsMultipleSelection = false
        p.beginSheetModal(for: window) { r in
            if r == .OK, let u = p.url { self.load(u) }
        }
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.beginSheetModal(for: window, completionHandler: nil)
    }

    func load(_ url: URL) {
        if busy { return }
        guard let src = PDFSource(url: url) else {
            alert("This PDF cannot be opened", "The file is damaged or protected by a password.")
            return
        }
        source = src
        all = []
        collection.reloadData()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        drop.title = url.lastPathComponent
        drop.subtitle = "\(src.pageCount) pages · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) · drop another PDF to replace it"
        setBusy(true)
        setStatus("Looking for pictures…")
        worker.async {
            let found = src.scan { p, n in
                DispatchQueue.main.async {
                    self.progress.doubleValue = Double(p) / Double(n)
                    self.setStatus("Looking for pictures… page \(p) of \(n)")
                }
            }
            DispatchQueue.main.async {
                self.all = found
                self.setBusy(false)
                self.applyAuto()
                self.refreshStatus()
            }
        }
    }

    /// Folder beside the PDF; when that place is locked, asks where to save.
    func outputFolder(_ src: PDFSource, _ suffix: String, then: @escaping (URL) -> Void) {
        let dir = src.url.deletingLastPathComponent().appendingPathComponent("\(src.base)-\(suffix)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            then(dir)
        } catch {
            let p = NSOpenPanel()
            p.title = "Choose where to save"
            p.canChooseFiles = false
            p.canChooseDirectories = true
            p.canCreateDirectories = true
            p.beginSheetModal(for: window) { r in
                guard r == .OK, let u = p.url else { return }
                let d = u.appendingPathComponent("\(src.base)-\(suffix)", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                    then(d)
                } catch { self.alert("Cannot save there", error.localizedDescription) }
            }
        }
    }

    @objc func runExport() {
        guard let src = source, !busy else { return }
        let q = quality
        if imagesMode {
            let list = all.filter { $0.selected }
            if list.isEmpty { alert("Nothing ticked", "Tick at least one picture to export."); return }
            outputFolder(src, "images") { dir in
                self.setBusy(true)
                self.worker.async {
                    var done = 0, failed = 0, copied = 0
                    for (i, c) in list.enumerated() {
                        if let mode = src.export(c, to: dir.appendingPathComponent(src.fileName(c)), quality: q) {
                            done += 1
                            if mode == "copy" { copied += 1 }
                        } else { failed += 1 }
                        DispatchQueue.main.async {
                            self.progress.doubleValue = Double(i + 1) / Double(list.count)
                            self.setStatus("Exporting picture \(i + 1) of \(list.count)…")
                        }
                    }
                    DispatchQueue.main.async { self.finish(dir, "\(done) pictures exported", failed) }
                }
            }
        } else {
            let sp = spreads
            let ppi = ppis[ppiPopup.indexOfSelectedItem]
            let groups = src.groups(spreads: sp)
            outputFolder(src, sp ? "spreads" : "pages") { dir in
                self.setBusy(true)
                self.worker.async {
                    var done = 0, failed = 0
                    for (i, g) in groups.enumerated() {
                        if src.exportGroup(g, ppi: ppi, to: dir.appendingPathComponent(src.groupName(g, spreads: sp)), quality: q) { done += 1 } else { failed += 1 }
                        DispatchQueue.main.async {
                            self.progress.doubleValue = Double(i + 1) / Double(groups.count)
                            self.setStatus("Exporting file \(i + 1) of \(groups.count)…")
                        }
                    }
                    DispatchQueue.main.async { self.finish(dir, "\(done) files exported", failed) }
                }
            }
        }
    }

    func finish(_ dir: URL, _ text: String, _ failed: Int) {
        setBusy(false)
        setStatus(failed > 0 ? "\(text), \(failed) failed · \(dir.lastPathComponent)" : "\(text) · \(dir.lastPathComponent)", failed > 0 ? cRed : cGreen)
        NSSound(named: failed > 0 ? "Basso" : "Glass")?.play()
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
