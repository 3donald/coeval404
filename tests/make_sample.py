# Builds tests/sample.pdf by hand so every case is under control.
import io, zlib, sys, random
from PIL import Image, ImageFilter, ImageChops

random.seed(7)
def photo(w, h, tint=None):
    n = Image.effect_noise((w // 8, h // 8), 60).resize((w, h), Image.BICUBIC).filter(ImageFilter.GaussianBlur(3))
    if tint is None:
        r = n; g = ImageChops.offset(n, w // 3, 0); b = ImageChops.offset(n, 0, h // 3)
        return Image.merge("RGB", (r, g, b))
    return n

def jpeg(im, **kw):
    b = io.BytesIO(); im.save(b, "JPEG", quality=92, **kw); return b.getvalue()

objs = []
def add(body):
    objs.append(body if isinstance(body, bytes) else body.encode()); return len(objs)
def stream(d, data):
    return ("<< %s /Length %d >>\nstream\n" % (d, len(data))).encode() + data + b"\nendstream"
def img(w, h, cs, data, flt, extra="", bpc=8):
    f = (" /Filter /%s" % flt) if flt else ""
    return add(stream("/Type /XObject /Subtype /Image /Width %d /Height %d /BitsPerComponent %d /ColorSpace %s%s%s" % (w, h, bpc, cs, f, extra), data))

cat = add(b""); pages = add(b"")

# A: RGB JPEG, DeviceRGB -> copied untouched
A = img(1200, 1500, "/DeviceRGB", jpeg(photo(1200, 1500)), "DCTDecode")
# logo (tiny) and 1-bit stencil mask -> dropped
logo = img(120, 120, "/DeviceRGB", zlib.compress(photo(120, 120).tobytes()), "FlateDecode")
mask = add(stream("/Type /XObject /Subtype /Image /Width 800 /Height 800 /BitsPerComponent 1 /ImageMask true /Filter /FlateDecode", zlib.compress(b"\xaa" * (100 * 800))))
# cyan CMYK picture: C full, K varies
k = photo(1000, 1400, tint=True).point(lambda v: v * 2 // 3)
zero = Image.new("L", (1000, 1400), 0); full = Image.new("L", (1000, 1400), 255)
cmyk = Image.merge("CMYK", (full, zero, zero, k))
# B: Photoshop-style CMYK JPEG (inverted data) + Decode array
B = img(1000, 1400, "/DeviceCMYK", jpeg(cmyk), "DCTDecode", " /Decode [1 0 1 0 1 0 1 0]")
# C: PDF-style CMYK JPEG (plain data, no Decode), as InDesign writes it
C = img(1000, 1400, "/DeviceCMYK", jpeg(ImageChops.invert(cmyk)), "DCTDecode")
# flat colour box -> unticked
flat = img(900, 900, "/DeviceRGB", zlib.compress(Image.new("RGB", (900, 900), (200, 30, 30)).tobytes()), "FlateDecode")
# D: Flate RGB
D = img(800, 1000, "/DeviceRGB", zlib.compress(photo(800, 1000).tobytes()), "FlateDecode")
# E: gray JPEG
E = img(900, 1200, "/DeviceGray", jpeg(photo(900, 1200, tint=True)), "DCTDecode")
# F: indexed Flate inside a Form XObject
pal = photo(700, 900).quantize(64)
palette = bytes(pal.getpalette()[:192])
F = img(700, 900, "[/Indexed /DeviceRGB 63 <%s>]" % palette.hex(), zlib.compress(pal.tobytes()), "FlateDecode")
form = add(stream("/Type /XObject /Subtype /Form /BBox [0 0 600 800] /Resources << /XObject << /Im0 %d 0 R >> >>" % F, b"q 200 0 0 260 380 20 cm /Im0 Do Q"))
# G: small photo -> unticked
G = img(400, 600, "/DeviceRGB", jpeg(photo(400, 600)), "DCTDecode")

def page(xobjs, content):
    c = add(stream("", content.encode()))
    res = " ".join("/%s %d 0 R" % (n, o) for n, o in xobjs)
    return add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 600 800] /Resources << /XObject << %s >> >> /Contents %d 0 R >>" % (pages, res, c))

p1 = page([("Im0", A), ("Im1", logo), ("Im2", mask)], "q 500 0 0 625 50 120 cm /Im0 Do Q q 60 0 0 60 20 20 cm /Im1 Do Q 0 0 0 rg q 80 0 0 80 500 20 cm /Im2 Do Q")
p2 = page([("Im0", B), ("Im1", C), ("Im2", flat)], "q 280 0 0 392 10 380 cm /Im0 Do Q q 280 0 0 392 310 380 cm /Im1 Do Q q 200 0 0 200 20 20 cm /Im2 Do Q")
p3 = page([("Im0", D), ("Im1", A), ("Im2", E), ("Fm0", form), ("Im3", G)], "q 240 0 0 300 10 480 cm /Im0 Do Q q 240 0 0 300 310 480 cm /Im1 Do Q q 240 0 0 320 10 120 cm /Im2 Do Q /Fm0 Do q 100 0 0 150 270 300 cm /Im3 Do Q")
objs[cat - 1] = ("<< /Type /Catalog /Pages %d 0 R >>" % pages).encode()
objs[pages - 1] = ("<< /Type /Pages /Kids [%d 0 R %d 0 R %d 0 R] /Count 3 >>" % (p1, p2, p3)).encode()

out = b"%PDF-1.7\n"; offs = []
for i, o in enumerate(objs):
    offs.append(len(out)); out += b"%d 0 obj\n" % (i + 1) + o + b"\nendobj\n"
x = len(out)
out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1) + b"".join(b"%010d 00000 n \n" % o for o in offs)
out += b"trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, cat, x)
open(sys.argv[1], "wb").write(out)
