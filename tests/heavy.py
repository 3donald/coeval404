"""Adds 110 MB of fake pictures to the sample, like the real heavy files."""
import os, shutil, sys, zipfile
shutil.copy("tests/sample.xlsx", sys.argv[1])
with zipfile.ZipFile(sys.argv[1], "a") as z:
    for i in range(22): z.writestr(f"xl/media/big{i}.png", os.urandom(5_000_000))
