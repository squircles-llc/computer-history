"""Writes src/tables.rs from Unicode's own data: Python's unicodedata (its version is written in the file) and
confusables.txt of Unicode Technical Standard #39 (https://www.unicode.org/Public/security/latest/confusables.txt).
Usage: python3 tables.py confusables.txt > src/tables.rs"""
import sys, unicodedata

# Apostrophes: what UTS #39 finds confusable with U+0027 and is no letter of a script's alphabet (not Lu, Ll, Lo)
# nor a mark (M): punctuation, symbols and modifier letters, such as U+2019 and the Ukrainian U+02BC.
apostrophes = []
for line in open(sys.argv[1], encoding="utf-8-sig"):
    fields = [f.strip() for f in line.split("#")[0].split(";")]
    if len(fields) < 2 or fields[1] != "0027" or " " in fields[0]:
        continue
    c = chr(int(fields[0], 16))
    if unicodedata.category(c)[0] == "M" or unicodedata.category(c) in ("Lu", "Ll", "Lo"):
        continue
    apostrophes.append(ord(c))
# Decimal digits: the zero of every run of ten with General_Category Nd.
zeros = [c for c in range(0x110000) if unicodedata.category(chr(c)) == "Nd" and unicodedata.decimal(chr(c)) == 0]
print(f"// Written by tables.py from Unicode {unicodedata.unidata_version} and UTS #39 confusables.txt. Do not edit.")
print(f"pub const APOSTROPHES: [u32; {len(apostrophes)}] = [{', '.join(hex(c) for c in sorted(apostrophes))}];")
print(f"pub const DIGIT_ZEROS: [u32; {len(zeros)}] = [{', '.join(hex(c) for c in zeros)}];")
