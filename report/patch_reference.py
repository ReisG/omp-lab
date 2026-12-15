#!/usr/bin/env python3
"""Patch a pandoc default reference.docx into a Russian lab-report style.

- Times New Roman everywhere (theme major+minor fonts)
- body: 14 pt, 1.5 line spacing, justified, first-line indent 1.25 cm
- headings: black, bold, H1 16 pt / H2-H9 14 pt
- A4 page, GOST-ish margins (left 3 cm, right 1.5 cm, top/bottom 2 cm)
- footer with centered page number

Usage: python3 patch_reference.py reference.docx
"""
import os
import re
import sys
import zipfile

REF = sys.argv[1] if len(sys.argv) > 1 else "reference.docx"
TNR = "Times New Roman"

zin = zipfile.ZipFile(REF)
items = {n: zin.read(n) for n in zin.namelist()}
zin.close()


def sx(name):
    return items[name].decode("utf-8")


def put(name, text):
    items[name] = text.encode("utf-8")


def style_block(s, styleid):
    return re.search(r'(<w:style [^>]*w:styleId="%s"[^>]*>)(.*?)(</w:style>)' % styleid, s, re.S)


# ---------- 1. theme fonts -> Times New Roman ----------
t = sx("word/theme/theme1.xml")
t = re.sub(r'(<a:majorFont>\s*<a:latin typeface=")[^"]*(")', r"\1" + TNR + r"\2", t)
t = re.sub(r'(<a:minorFont>\s*<a:latin typeface=")[^"]*(")', r"\1" + TNR + r"\2", t)
put("word/theme/theme1.xml", t)

# ---------- 2. styles.xml ----------
s = sx("word/styles.xml")

# 2a. docDefaults: 14 pt; paragraphs: no extra space after, 1.5 spacing, justified
s = re.sub(r'(<w:rPrDefault>\s*<w:rPr>.*?)<w:sz w:val="\d+" />', r'\1<w:sz w:val="28" />', s, count=1, flags=re.S)
s = re.sub(r'(<w:rPrDefault>\s*<w:rPr>.*?)<w:szCs w:val="\d+" />', r'\1<w:szCs w:val="28" />', s, count=1, flags=re.S)
s = re.sub(
    r'<w:pPrDefault>\s*<w:pPr>\s*<w:spacing[^>]*/>\s*</w:pPr>\s*</w:pPrDefault>',
    '<w:pPrDefault><w:pPr><w:spacing w:after="0" w:line="360" w:lineRule="auto" />'
    '<w:jc w:val="both" /></w:pPr></w:pPrDefault>',
    s,
)

# 2b. BodyText: kill extra paragraph spacing, add first-line indent 1.25 cm (709 twips)
m = style_block(s, "BodyText")
if m:
    inner = m.group(2)
    inner = re.sub(r'<w:spacing[^>]*/>', '<w:spacing w:before="0" w:after="0" /><w:ind w:firstLine="709" />', inner)
    s = s[: m.start(2)] + inner + s[m.end(2):]

# Compact (list items): no first-line indent
m = style_block(s, "Compact")
if m:
    inner = m.group(2)
    if "<w:ind" not in inner:
        inner = re.sub(r'(<w:spacing[^>]*/>)', r'\1<w:ind w:firstLine="0" />', inner)
    s = s[: m.start(2)] + inner + s[m.end(2):]

# 2c. headings: black + bold + sizes (H1 16 pt, H2..H9 14 pt)
for lvl in range(1, 10):
    sid = "Heading%d" % lvl
    m = style_block(s, sid)
    if not m:
        continue
    inner = m.group(2)
    size = "32" if lvl == 1 else "28"
    inner = re.sub(r'<w:sz w:val="\d+" />', '<w:sz w:val="%s" />' % size, inner)
    inner = re.sub(r'<w:szCs w:val="\d+" />', '<w:szCs w:val="%s" />' % size, inner)
    if "<w:b " not in inner and "<w:b/>" not in inner and "<w:b />" not in inner:
        inner = inner.replace("<w:rPr>", "<w:rPr><w:b /><w:bCs />", 1)
    s = s[: m.start(2)] + inner + s[m.end(2):]

# 2d. any remaining blue heading colors (incl. linked *Char styles, TOCHeading) -> auto
s = re.sub(r'<w:color w:val="0F4761"[^>]*/>', '<w:color w:val="auto" />', s)
s = re.sub(r'<w:color w:val="365F91"[^>]*/>', '<w:color w:val="auto" />', s)

# 2e. Title a bit smaller (20 pt); drop stray numPr in Subtitle
m = style_block(s, "Title")
if m:
    inner = re.sub(r'<w:sz w:val="\d+" />', '<w:sz w:val="40" />', m.group(2))
    inner = re.sub(r'<w:szCs w:val="\d+" />', '<w:szCs w:val="40" />', inner)
    s = s[: m.start(2)] + inner + s[m.end(2):]
m = style_block(s, "Subtitle")
if m:
    inner = re.sub(r"<w:numPr>.*?</w:numPr>", "", m.group(2), flags=re.S)
    s = s[: m.start(2)] + inner + s[m.end(2):]

# 2f. Table style: drop the border under the header row (tables are figures)
m = re.search(r'<w:style [^>]*w:styleId="Table".*?</w:style>', s, re.S)
if m:
    block = m.group(0)
    nb = re.sub(r'<w:tblStylePr w:type="firstRow">.*?</w:tblStylePr>', "", block, flags=re.S)
    if nb != block:
        s = s.replace(block, nb)

# 2g. Style for code blocks (pandoc's default reference has none):
#     Consolas 9pt, single spacing, left-aligned, light gray background.
#     9pt chosen so the longest listing line (number + 80 chars) fits the page.
CODE_STYLE = (
    '<w:style w:type="paragraph" w:styleId="SourceCode">'
    '<w:name w:val="Source Code" /><w:basedOn w:val="Normal" /><w:qFormat />'
    '<w:pPr><w:spacing w:before="0" w:after="0" w:line="220" w:lineRule="auto" />'
    '<w:ind w:left="0" w:firstLine="0" /><w:jc w:val="left" />'
    '<w:shd w:val="clear" w:color="auto" w:fill="E5E5E5" /></w:pPr>'
    '<w:rPr><w:rFonts w:ascii="Consolas" w:hAnsi="Consolas" w:cs="Consolas" />'
    '<w:sz w:val="18" /><w:szCs w:val="18" /></w:rPr>'
    "</w:style>"
)
if 'w:styleId="SourceCode"' not in s:
    s = s.replace("</w:styles>", CODE_STYLE + "</w:styles>")

put("word/styles.xml", s)

# ---------- 3. document.xml: A4 + margins + footer reference ----------
d = sx("word/document.xml")
if "xmlns:r=" not in d.split("<w:body")[0]:
    d = d.replace(
        "<w:document ",
        '<w:document xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" ',
        1,
    )
sect = (
    '<w:sectPr>'
    '<w:footerReference w:type="default" r:id="rId100" />'
    '<w:footnotePr><w:numRestart w:val="eachSect" /></w:footnotePr>'
    '<w:pgSz w:w="11906" w:h="16838" />'
    '<w:pgMar w:top="1134" w:right="850" w:bottom="1134" w:left="1701" '
    'w:header="709" w:footer="709" w:gutter="0" />'
    "</w:sectPr>"
)
if "<w:sectPr" in d:
    d = re.sub(r"<w:sectPr>.*?</w:sectPr>", sect, d, count=1, flags=re.S)
else:
    d = d.replace("</w:body>", sect + "</w:body>")
put("word/document.xml", d)

# ---------- 4. footer1.xml with centered PAGE field ----------
RPR = (
    '<w:rPr><w:rFonts w:ascii="%s" w:hAnsi="%s" /><w:sz w:val="24" /></w:rPr>' % (TNR, TNR)
)
footer = (
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
    '<w:ftr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" '
    'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
    "<w:p><w:pPr><w:jc w:val=\"center\" />" + RPR + "</w:pPr>"
    "<w:r>" + RPR + '<w:fldChar w:fldCharType="begin" /></w:r>'
    "<w:r>" + RPR + '<w:instrText xml:space="preserve"> PAGE </w:instrText></w:r>'
    "<w:r>" + RPR + '<w:fldChar w:fldCharType="end" /></w:r>'
    "</w:p></w:ftr>"
)
items["word/footer1.xml"] = footer.encode("utf-8")

# ---------- 5. relationship for the footer ----------
rels = sx("word/_rels/document.xml.rels")
if "rId100" not in rels:
    rels = rels.replace(
        "</Relationships>",
        '<Relationship Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" '
        'Id="rId100" Target="footer1.xml" /></Relationships>',
    )
    put("word/_rels/document.xml.rels", rels)

# ---------- 6. content type for the footer ----------
ct = sx("[Content_Types].xml")
if "/word/footer1.xml" not in ct:
    ct = ct.replace(
        "</Types>",
        '<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-'
        'officedocument.wordprocessingml.footer+xml" /></Types>',
    )
    put("[Content_Types].xml", ct)

# ---------- write back ----------
tmp = REF + ".tmp"
zout = zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED)
for name, data in items.items():
    zout.writestr(name, data)
zout.close()
os.replace(tmp, REF)
print("reference.docx patched:", REF)