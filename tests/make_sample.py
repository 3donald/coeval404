"""Makes the synthetic workbooks used by test.sh (needs openpyxl and Pillow)."""
import datetime as dt, io, openpyxl
from openpyxl.drawing.image import Image
from openpyxl.cell.rich_text import CellRichText, TextBlock
from openpyxl.cell.text import InlineFont
from PIL import Image as P
w = openpyxl.Workbook(); s = w.active; s.title = "Products"
s.append(["Photo", "Code", "Description", "Price", "Size", "Date", "Discount", "Number", "Total", "Link"])
s.append([None, "DA-B-SH-HEE-001", 'Heels, "red" satin\nwith bow', 120, 38.5, dt.date(2026, 12, 27), 0.15, 23, "=D2*2", "https://example.com/?a=1&b=2"])
s.append([None, "DA-R-BG-C&P-002", "Borsa è più; élite 日本", 27.300000000000001, "37/38", dt.datetime(2026, 3, 1, 9, 30), 0.07, 5, None, True])
s.append([])
s.append([None, "0012", CellRichText("plain ", TextBlock(InlineFont(b=True), "bold")), 1234567890123, " space ", dt.time(18, 45), None, 100])
for r in (2, 3): s.cell(r, 7).number_format = "0%"
for r in (2, 3, 5): s.cell(r, 8).number_format = "000"
s["D2"].number_format = '"€" #,##0.00'
s["C9"].number_format = "yyyy-mm-dd"  # formatted but empty
b = io.BytesIO(); P.effect_noise((600, 600), 90).convert("RGB").save(b, "PNG")
s.add_image(Image(b), "A2")
t = w.create_sheet("Rent / prices"); t["B2"] = "3 days"; t["C2"] = 45; t.merge_cells("B3:C3"); t["B3"] = "merged"
w.create_sheet("Empty")
w.save("tests/sample.xlsx")
o = openpyxl.Workbook(); o.active.append(["Code", "Price"]); o.active.append(["A1", 10]); o.save("tests/single.xlsx")
