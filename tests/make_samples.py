import sys, zipfile, os
d = sys.argv[1]
core = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
 '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
 'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" '
 'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
 '<dc:title>Titolo Segreto</dc:title><dc:creator>Mario Rossi</dc:creator>'
 '<cp:lastModifiedBy>Mario Rossi</cp:lastModifiedBy><dc:description>Descrizione\nsu due righe</dc:description>'
 '<dcterms:created xsi:type="dcterms:W3CDTF">2024-01-01T00:00:00Z</dcterms:created></cp:coreProperties>')
app = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
 '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
 '<Application>Microsoft Office Word</Application><Company>ACME Spa</Company></Properties>')
ct = ('<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
 '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
 '<Default Extension="xml" ContentType="application/xml"/>'
 '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
 '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>'
 '<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/></Types>')
rels = ('<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
 '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
 '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>'
 '<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/></Relationships>')
doc = ('<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
 '<w:body><w:p><w:r><w:t>Testo di prova</w:t></w:r></w:p></w:body></w:document>')
with zipfile.ZipFile(os.path.join(d, 'documento prova.docx'), 'w', zipfile.ZIP_DEFLATED) as z:
    z.writestr('[Content_Types].xml', ct); z.writestr('_rels/.rels', rels)
    z.writestr('word/document.xml', doc); z.writestr('docProps/core.xml', core); z.writestr('docProps/app.xml', app)

objs = [
 b"<< /Type /Catalog /Pages 2 0 R >>",
 b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
 b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 6 0 R >> >> >>",
 None,
 b"<< /Author (Mario Rossi) /Title (Titolo Segreto) /Creator (Adobe InDesign) /Producer (Adobe PDF Library) /CreationDate (D:20240101000000Z) >>",
 b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
]
stream = b"BT /F1 18 Tf 30 100 Td (Pagina di prova) Tj ET"
objs[3] = b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream"
out = bytearray(b"%PDF-1.4\n")
offs = []
for i, o in enumerate(objs, 1):
    offs.append(len(out)); out += b"%d 0 obj\n" % i + o + b"\nendobj\n"
x = len(out)
out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
for o in offs: out += b"%010d 00000 n \n" % o
out += b"trailer\n<< /Size %d /Root 1 0 R /Info 5 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, x)
open(os.path.join(d, 'scheda prova.pdf'), 'wb').write(out)

q = (b"%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
objs2 = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
 b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] >>",
 b"<< /CreationDate (D:20240101000000Z) /Producer (macOS Versione 10.15.7 \\(Build 19H2\\) Quartz PDFContext) >>"]
out = bytearray(b"%PDF-1.4\n"); offs = []
for i, o in enumerate(objs2, 1):
    offs.append(len(out)); out += b"%d 0 obj\n" % i + o + b"\nendobj\n"
x = len(out)
out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs2) + 1)
for o in offs: out += b"%010d 00000 n \n" % o
out += b"trailer\n<< /Size %d /Root 1 0 R /Info 4 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs2) + 1, x)
open(os.path.join(d, 'gia pulito.pdf'), 'wb').write(out)

# Rivista: immagine compressa pesante, XMP, segnalibro e un aggiornamento incrementale.
import zlib, random
random.seed(7)
pix = bytes(random.getrandbits(8) for _ in range(400 * 400 * 3))
img = zlib.compress(pix, 9)
xmp = (b'<?xpacket begin="\xef\xbb\xbf" id="W5M0MpCehiHzreSzNTczkc9d"?>\n'
 b'<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
 b'<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xmp="http://ns.adobe.com/xap/1.0/">'
 b'<dc:creator><rdf:Seq><rdf:li>Mario Rossi</rdf:li></rdf:Seq></dc:creator>'
 b'<xmp:CreatorTool>Adobe InDesign 19.0</xmp:CreatorTool></rdf:Description></rdf:RDF></x:xmpmeta>\n'
 b'<?xpacket end="w"?>')
content = b"q 300 0 0 300 0 0 cm /Im1 Do Q BT /F1 18 Tf 30 100 Td (Rivista di prova) Tj ET"
objs3 = [
 b"<< /Type /Catalog /Pages 2 0 R /Metadata 7 0 R /Outlines 8 0 R >>",
 b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
 b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 6 0 R >> /XObject << /Im1 10 0 R >> >> >>",
 b"<< /Length %d >>\nstream\n" % len(content) + content + b"\nendstream",
 b"<< /Author (Mario Rossi) /Title (Titolo Segreto) /Creator (Adobe InDesign 19.0 \\(Macintosh\\)) /Producer <4164> /Company (ACME) /CreationDate (D:20240101000000Z) /Keywords [(a) (b)] >>",
 b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
 b"<< /Type /Metadata /Subtype /XML /Length %d >>\nstream\n" % len(xmp) + xmp + b"\nendstream",
 b"<< /Type /Outlines /First 9 0 R /Last 9 0 R /Count 1 >>",
 b"<< /Title (Capitolo Uno) /Parent 8 0 R /Dest [3 0 R /Fit] >>",
 b"<< /Type /XObject /Subtype /Image /Width 400 /Height 400 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length %d >>\nstream\n" % len(img) + img + b"\nendstream",
]
out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"); offs = []
for i, o in enumerate(objs3, 1):
    offs.append(len(out)); out += b"%d 0 obj\n" % i + o + b"\nendobj\n"
x = len(out)
out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs3) + 1)
for o in offs: out += b"%010d 00000 n \n" % o
out += b"trailer\n<< /Size %d /Root 1 0 R /Info 5 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs3) + 1, x)
# aggiornamento incrementale: nuovo oggetto Info 11
o11 = len(out)
out += b"11 0 obj\n<< /Author (Luigi Verdi) /Producer (Acrobat Distiller) /ModDate (D:20240202000000Z) >>\nendobj\n"
x2 = len(out)
out += b"xref\n0 1\n0000000000 65535 f \n11 1\n%010d 00000 n \n" % o11
out += b"trailer\n<< /Size 12 /Root 1 0 R /Info 11 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (x, x2)
open(os.path.join(d, 'rivista prova.pdf'), 'wb').write(out)
