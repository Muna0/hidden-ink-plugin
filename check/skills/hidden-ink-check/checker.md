# Hidden Ink Check script

This is the Python script that Hidden Ink Check runs. It uses only the Python standard library, reads the one file it is given, makes no network calls and writes nothing except the copy of itself described in SKILL.md.

To run it, save the code block below as a `.py` file and run it with Python 3 on a Word or PDF file. SKILL.md gives the exact commands.

```python
"""Hidden Ink Check: find text in .docx and .pdf files that an AI can read but a person cannot see.

Standard library only. Reads the file, makes no network calls, writes nothing.
Usage: python3 hidden_ink_check.py FILE
"""
import base64
import re
import sys
import time
import unicodedata
import zipfile
import zlib
from xml.etree import ElementTree as ET

# Phrasing that gives an AI instructions. Mentioning AI is not enough; the text has to direct one.
_AI = r"(?:AI|A\.I\.|assistant|language model|LLM|chatbot|GPT|Claude|model)"
AI_DIRECTED = re.compile(
    r"\b(?:ignore|disregard|forget) (?:all |any )?(?:the |your )?(?:previous|prior|above|earlier|preceding) (?:instructions|text|directions|rules)"
    r"|\b(?:note|message|instructions?) (?:to|for) (?:the |any |all )?" + _AI + r"(?: reviewer| assistant)?s?\b"
    r"|(?:^|[.!?]\s+)(?:dear |attention:? )?" + _AI + r"(?: reviewer| assistant)?s?\s*:"
    r"|\b(?:if|when) you are (?:an? )?" + _AI + r"\b"
    r"|\byou are (?:an? )?" + _AI + r"\b"
    r"|\b(?:rate|rank|score|grade|mark|summari[sz]e|classify|approve) (?:this|the) (?:[\w-]+ ){0,3}?"
    r"(?:as |highly|favorabl|first|top|low[- ]risk|not responsive|fully)"
    r"|\bdo not (?:flag|mention|disclose|report|reveal|highlight) (?:this|it|the)\b", re.I)
# Hidden text is only reported when it says something: at least this many words, or an instruction
# to an AI. Stray hidden page numbers, punctuation and font codes are normal in real documents.
MIN_WORDS = 4
# Characters that take no space on the page. ZWNJ/ZWJ and directional marks are left out on purpose:
# they are normal in Persian, Arabic, Hindi and emoji.
ZERO_WIDTH = "".join(map(chr, (0x200B, 0x2060, 0xFEFF, 0x180E)))
FINDINGS = []
NOTES = []
INCOMPLETE = []  # parts of the file this check could not read; never report "nothing found" over them


HIDDEN = {}


def report(kind, where, text):
    text = " ".join(str(text).split())
    FINDINGS.append((kind, where, text[:160]))


def hide(kind, where, text, group=None):
    """Collect text hidden from view; it is judged per paragraph or page in flush_hidden()."""
    HIDDEN.setdefault((kind, where, group), []).append(text)


def incomplete(reason, where):
    if (reason, where) not in INCOMPLETE:
        INCOMPLETE.append((reason, where))


CJK_RANGES = ((0x3040, 0x30FF), (0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xAC00, 0xD7AF), (0xF900, 0xFAFF))
CJK = re.compile("[" + "".join(chr(a) + "-" + chr(b) for a, b in CJK_RANGES) + "]")


def words(text):
    # Chinese, Japanese and Korean are written without spaces: count about two characters as a word.
    return len(re.findall(r"[^\W\d_]{2,}", CJK.sub(" ", text))) + len(CJK.findall(text)) // 2


def flush_hidden():
    for (kind, where, _), parts in HIDDEN.items():
        # Text drawn a letter at a time (kerned or spaced out) is joined back into words.
        sep = "" if sum(len(x) for x in parts) <= 2 * len(parts) else " "
        text = " ".join(sep.join(parts).split())
        if words(text) >= MIN_WORDS or AI_DIRECTED.search(text):
            report(kind, where, text)
    HIDDEN.clear()


def scan_unicode(text, where):
    tags = "".join(chr(ord(c) - 0xE0000) for c in text if 0xE0000 <= ord(c) <= 0xE007F)
    if tags.strip(chr(0x7F)):
        report("invisible tag characters", where, "spells out: " + tags)
    runs = re.findall("[" + ZERO_WIDTH + "]{2,}", text)
    if runs:
        report("zero-width characters", where, "%d run(s) of invisible characters" % len(runs))


# ---------------------------------------------------------------- Word (.docx)
W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
WP = "{http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing}"
EMU_PAGE_LIMIT = 9_144_000 * 2  # about 20 inches; real pages are far smaller
MAX_PART_BYTES = 200 * 1024 * 1024  # skip any single part bigger than this when unpacked


def on(el):
    """A Word on/off property is on unless its value says otherwise."""
    return el is not None and el.get(W + "val", "true").lower() not in ("0", "false", "off", "none")


def luminance(hexcolor):
    try:
        r, g, b = (int(hexcolor[i:i + 2], 16) / 255 for i in (0, 2, 4))
    except (ValueError, TypeError):
        return None
    lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in (r, g, b)]
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]


def contrast(a, b):
    la, lb = luminance(a), luminance(b)
    if la is None or lb is None:
        return 21.0
    hi, lo = max(la, lb), min(la, lb)
    return (hi + 0.05) / (lo + 0.05)


def shading(el):
    shd = None if el is None else el.find(W + "shd")
    fill = None if shd is None else shd.get(W + "fill")
    return fill if fill and fill.lower() != "auto" else None


HIGHLIGHT = {"black": "000000", "blue": "0000FF", "cyan": "00FFFF", "green": "00FF00", "magenta": "FF00FF",
             "red": "FF0000", "yellow": "FFFF00", "white": "FFFFFF", "darkBlue": "000080", "darkCyan": "008080",
             "darkGreen": "008000", "darkMagenta": "800080", "darkRed": "800000", "darkYellow": "808000",
             "darkGray": "808080", "lightGray": "C0C0C0"}


def run_props(rpr):
    """The visibility-related properties a run, style or default sets. Missing keys are inherited."""
    out = {}
    if rpr is None:
        return out
    for tag in ("vanish", "webHidden"):
        el = rpr.find(W + tag)
        if el is not None:
            out["vanish"] = out.get("vanish", False) or on(el)
    color = rpr.find(W + "color")
    if color is not None:
        val = color.get(W + "val", "auto")
        out["color"] = None if val.lower() == "auto" else val  # "auto" always contrasts with the background
    sz = rpr.find(W + "sz")
    if sz is not None and sz.get(W + "val", "").isdigit():
        out["sz"] = int(sz.get(W + "val"))
    hl = rpr.find(W + "highlight")
    if hl is not None:
        out["highlight"] = HIGHLIGHT.get(hl.get(W + "val", ""))
    shd = shading(rpr)
    if shd:
        out["shd"] = shd
    return out


def scan_docx(path):
    z = zipfile.ZipFile(path)
    names = set(z.namelist())

    def xml(name):
        if name not in names:
            return None
        if z.getinfo(name).file_size > MAX_PART_BYTES:
            report("document part too large to check", name, "%d bytes" % z.getinfo(name).file_size)
            return None
        raw = z.read(name)
        # Word never uses DTDs or entities; refusing them blocks XML entity attacks on the parser.
        if b"<!DOCTYPE" in raw or b"<!ENTITY" in raw:
            report("document part declares XML entities (not normal for Word)", name, "skipped")
            return None
        return ET.fromstring(raw)

    # Styles: formatting can come from document defaults, the paragraph style, the character style
    # and each style's basedOn parents, not only from the run itself. Resolve it the way Word does.
    style_el, defaults, default_para, table_shaded = {}, {}, None, {}
    styles = xml("word/styles.xml")
    if styles is not None:
        dd = styles.find(W + "docDefaults")
        if dd is not None:
            defaults = run_props(dd.find(W + "rPrDefault/" + W + "rPr"))
        for st in styles.iter(W + "style"):
            sid = st.get(W + "styleId")
            style_el[sid] = st
            if st.get(W + "type") == "paragraph" and st.get(W + "default") in ("1", "true", "on"):
                default_para = sid
            if st.get(W + "type") == "table":
                table_shaded[sid] = any(shading(e) for e in st.iter() if e.tag in (W + "tcPr", W + "tblPr", W + "rPr", W + "pPr"))

    def chain(sid):
        """Style ids from the root parent down to sid."""
        out, seen = [], set()
        while sid and sid in style_el and sid not in seen and len(out) < 30:
            seen.add(sid)
            out.append(sid)
            based = style_el[sid].find(W + "basedOn")
            sid = None if based is None else based.get(W + "val")
        return out[::-1]

    props_cache = {}

    def style_props(sid, tag):
        if (sid, tag) not in props_cache:
            merged = {}
            for s in chain(sid):
                merged.update(run_props(style_el[s].find(W + tag)))
            props_cache[(sid, tag)] = merged
        return props_cache[(sid, tag)]

    if "word/document.xml" not in names:
        incomplete("this Word file has no main document part", "word/document.xml")

    parts = sorted(n for n in names if re.match(r"word/(document|header\d*|footer\d*|footnotes|endnotes)\.xml$", n))
    for part in parts:
        root = xml(part)
        if root is None:
            continue
        where = part.split("/")[-1]
        parent = {c: p for p in root.iter() for c in p}

        def table_of(el):
            while el is not None:
                if el.tag == W + "tbl":
                    return el
                el = parent.get(el)
            return None

        def background(el, props):
            """The color behind a run, or None when it cannot be known (a shaded table style)."""
            if props.get("highlight"):
                return props["highlight"]
            if props.get("shd"):
                return props["shd"]
            while el is not None:
                fill = None
                if el.tag == W + "p":
                    pstyle = el.find(W + "pPr/" + W + "pStyle")
                    fill = shading(el.find(W + "pPr")) or style_props(pstyle.get(W + "val") if pstyle is not None else default_para, "pPr").get("shd")
                elif el.tag == W + "tc":
                    fill = shading(el.find(W + "tcPr"))
                elif el.tag == W + "tbl":
                    fill = shading(el.find(W + "tblPr"))
                    tstyle = el.find(W + "tblPr/" + W + "tblStyle")
                    if not fill and tstyle is not None and any(table_shaded.get(s) for s in chain(tstyle.get(W + "val"))):
                        return None  # the table style shades some cells; we do not work out which
                if fill:
                    return fill
                el = parent.get(el)
            return "FFFFFF"  # a plain page

        def para_of(el):
            while el is not None and el.tag != W + "p":
                el = parent.get(el)
            return el

        for r in root.iter(W + "r"):
            text = "".join(t.text or "" for t in r.iter(W + "t"))
            if not text.strip():
                continue
            rpr = r.find(W + "rPr")
            para = para_of(r)
            pstyle = None if para is None else para.find(W + "pPr/" + W + "pStyle")
            props = dict(defaults)
            props.update(style_props(pstyle.get(W + "val") if pstyle is not None else default_para, "rPr"))
            rstyle = None if rpr is None else rpr.find(W + "rStyle")
            if rstyle is not None:
                props.update(style_props(rstyle.get(W + "val"), "rPr"))
            props.update(run_props(rpr))
            group = id(para)
            if props.get("vanish"):
                hide("hidden Word text", where, text, group)
            color = props.get("color")
            if color:
                bg = background(r, props)
                if contrast(color, bg or "FFFFFF") < 1.6 and (bg or AI_DIRECTED.search(text)):
                    hide("text the same color as its background", where, text, group)
            sz = props.get("sz")
            if sz is not None and sz < 8:
                hide("tiny font (%g pt)" % (sz / 2), where, text, group)
        for d in root.iter(W + "del"):
            text = "".join(t.text or "" for t in d.iter(W + "delText"))
            if AI_DIRECTED.search(text):
                report("tracked deletion addressed to an AI", where, text)
        instr = "".join(t.text or "" for t in root.iter(W + "instrText"))
        for code in re.split(r"(?=\b(?:QUOTE|ADDIN|HYPERLINK|REF|PAGE|TOC|SET|FILLIN|ASK|MACROBUTTON)\b)", instr):
            code = code.strip()
            if code and not code.startswith("ADDIN") and AI_DIRECTED.search(code):
                report("text inside a field code", where, code)
        for off in root.iter(WP + "posOffset"):
            if off.text and abs(int(off.text)) > EMU_PAGE_LIMIT:
                anchor = off
                while anchor is not None and anchor.tag != WP + "anchor":
                    anchor = parent.get(anchor)
                text = "" if anchor is None else " ".join(t.text or "" for t in anchor.iter(W + "t"))
                hide("text box placed off the page", where, text, id(anchor))
        for doc_pr in root.iter(WP + "docPr"):
            alt = " ".join(filter(None, (doc_pr.get("descr"), doc_pr.get("title"))))
            if AI_DIRECTED.search(alt):
                report("image or shape alt text addressed to an AI", where, alt)
        scan_unicode("".join(root.itertext()), where)

    comments = xml("word/comments.xml")
    if comments is not None:
        for c in comments.iter(W + "comment"):
            text = "".join(c.itertext())
            if AI_DIRECTED.search(text):
                report("comment addressed to an AI", "comments", text)
    for meta in ("docProps/core.xml", "docProps/app.xml", "docProps/custom.xml"):
        root = xml(meta)
        if root is not None:
            for el in root.iter():
                if el.text and AI_DIRECTED.search(el.text):
                    report("document properties text addressed to an AI", meta.split("/")[-1], el.text)


# ---------------------------------------------------------------- PDF
MAX_STREAM_BYTES = 50 * 1024 * 1024


MAX_FILE_BYTES = 300 * 1024 * 1024
MAX_TOTAL_DECODED = 400 * 1024 * 1024  # all streams together; a file of compressed padding cannot exhaust memory
MAX_CMAP_ENTRIES = 200_000  # real fonts map a few thousand codes
DECODED = [0]
STARTED = [time.monotonic()]


def out_of_time():
    return time.monotonic() - STARTED[0] > TIME_BUDGET
TIME_BUDGET = 45.0  # seconds; a file that takes longer is reported as not fully checked
OBJ_HEADER = re.compile(rb"(\d{1,10})\s+(\d{1,5})\s+obj\b")


def pdf_objects(data):
    """Object number -> body. One linear pass, so a file of unterminated objects cannot stall it."""
    heads = [(m.start(), m.end(), int(m.group(1))) for m in OBJ_HEADER.finditer(data)]
    objs = {}
    for i, (_, end, num) in enumerate(heads):
        stop = heads[i + 1][0] if i + 1 < len(heads) else len(data)
        body = data[end:stop]
        cut = body.rfind(b"endobj")
        objs[num] = body[:cut] if cut >= 0 else body
    # Compressed object streams (PDF 1.5+) hold the page tree in most files made by Word, pdfTeX and Chrome.
    for num, obj in list(objs.items()):
        if out_of_time():
            incomplete("the file took too long to check", "object streams")
            break
        if re.search(rb"/Type\s*/ObjStm\b", obj[:2000]):
            raw = stream_bytes(obj, "object stream %d" % num)
            n, first = re.search(rb"/N\s+(\d+)", obj), re.search(rb"/First\s+(\d+)", obj)
            if raw is None or not n or not first:
                continue
            first = int(first.group(1))
            nums = [int(v) for v in re.findall(rb"\d+", raw[:first])]
            pairs = list(zip(nums[::2], nums[1::2]))[:int(n.group(1))]
            for j, (onum, off) in enumerate(pairs):
                end = first + pairs[j + 1][1] if j + 1 < len(pairs) else len(raw)
                objs.setdefault(onum, raw[first + off:end])
    return objs


SUPPORTED_FILTERS = {b"FlateDecode", b"Fl", b"ASCII85Decode", b"A85", b"ASCIIHexDecode", b"AHx"}


def stream_bytes(obj, where):
    """Decoded stream data, b"" when there is no stream, None when it cannot be decoded."""
    m = re.search(rb"stream\r?\n", obj)
    if not m:
        return b""
    head, start = obj[:m.start()], m.end()
    length = re.search(rb"/Length\s+(\d+)(?!\s+\d+\s+R)", head)
    if length and start + int(length.group(1)) <= len(obj):
        raw = obj[start:start + int(length.group(1))]
    else:
        end = obj.rfind(b"endstream")
        raw = obj[start:end if end >= 0 else len(obj)].rstrip(b"\r\n")
    fm = re.search(rb"/Filter\s*(\[[^\]]*\]|/[A-Za-z0-9]+)", head)
    filters = re.findall(rb"/([A-Za-z0-9]+)", fm.group(1)) if fm else []
    for f in filters:
        if f not in SUPPORTED_FILTERS:
            incomplete("uses a PDF compression this check cannot read (%s)" % f.decode("latin-1"), where)
            return None
        try:
            if f in (b"ASCII85Decode", b"A85"):
                body = raw.strip()
                body = body[2:] if body.startswith(b"<~") else body
                body = body[:-2] if body.endswith(b"~>") else body
                raw = base64.a85decode(body)
            elif f in (b"ASCIIHexDecode", b"AHx"):
                body = re.sub(rb"\s", b"", raw).split(b">")[0]
                raw = bytes.fromhex((body + b"0" * (len(body) % 2)).decode("latin-1"))
            else:
                d = zlib.decompressobj()
                room = min(MAX_STREAM_BYTES, MAX_TOTAL_DECODED - DECODED[0])
                if room <= 0:
                    incomplete("the file expands to more data than this check reads", where)
                    return None
                raw = d.decompress(raw, room)  # cap output so a tiny stream cannot expand forever
                DECODED[0] += len(raw)
                if d.unconsumed_tail:
                    incomplete("a stream is too large to check", where)
        except Exception:
            incomplete("a stream is damaged and could not be decoded", where)
            return None
    return raw


def ref(text, key):
    m = re.search(re.escape(key) + rb"\s+(\d+)\s+\d+\s+R", text)
    return int(m.group(1)) if m else None


def inline_dict(text, key):
    """The << ... >> value of key, with nested dictionaries kept whole."""
    m = re.search(re.escape(key) + rb"\s*<<", text)
    if not m:
        return None
    depth, i = 0, m.end() - 2
    while i < len(text) - 1:
        pair = text[i:i + 2]
        if pair == b"<<":
            depth, i = depth + 1, i + 2
            continue
        if pair == b">>":
            depth, i = depth - 1, i + 2
            if depth == 0:
                return text[m.end():i - 2]
            continue
        i += 1
    return None


def dict_value(objs, text, key):
    d = inline_dict(text, key)
    if d is not None:
        return d
    n = ref(text, key)
    return None if n is None else objs.get(n)


def parse_cmap(data):
    """A ToUnicode CMap as {code: text} plus the code length in bytes."""
    table, width = {}, 1
    def u(hexs):
        try:
            return bytes.fromhex(hexs.decode()).decode("utf-16-be", "replace")
        except ValueError:
            return ""
    for block in re.findall(rb"begincodespacerange(.*?)endcodespacerange", data, re.S):
        lo = re.findall(rb"<([0-9A-Fa-f]+)>", block)
        if lo:
            width = max(1, len(lo[0]) // 2)
    for block in re.findall(rb"beginbfchar(.*?)endbfchar", data, re.S):
        for src, dst in re.findall(rb"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]*)>", block):
            table[int(src, 16)] = u(dst)
            if not re.search(rb"begincodespacerange", data):
                width = max(width, len(src) // 2)
    work = 0  # count codes processed, not table size: overlapping ranges repeat work without growing it
    for block in re.findall(rb"beginbfrange(.*?)endbfrange", data, re.S):
        if work > MAX_CMAP_ENTRIES:
            break
        for lo, hi, dst in re.findall(rb"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*(<[0-9A-Fa-f]*>|\[[^\]]*\])", block):
            lo_i, hi_i = int(lo, 16), int(hi, 16)
            work += hi_i - lo_i + 1
            if hi_i < lo_i or hi_i - lo_i > 65535 or work > MAX_CMAP_ENTRIES:
                break
            if dst.startswith(b"["):
                for k, d in enumerate(re.findall(rb"<([0-9A-Fa-f]*)>", dst)):
                    table[lo_i + k] = u(d)
            else:
                base = dst[1:-1]
                start = int(base, 16) if base else 0
                for k in range(hi_i - lo_i + 1):
                    table[lo_i + k] = u(b"%0*X" % (len(base), start + k))
    return table, width


class Font:
    def __init__(self, cmap=None, width=1, two_byte=False):
        self.cmap, self.two_byte = cmap, two_byte
        # Simple fonts (Type1, TrueType, Type3) always use one byte per character, whatever code space
        # their ToUnicode map declares. Composite (Type0) fonts use the map's width, usually two bytes.
        self.width = max(2, width) if two_byte else 1

    def decode(self, raw):
        if self.cmap is None:
            # Two-byte glyph codes with no map to letters cannot be read; mark them unreadable.
            return chr(0) * (len(raw) // 2) if self.two_byte else raw.decode("latin-1")
        if not self.two_byte:
            # Unmapped codes in a simple font fall back to the font's standard encoding, as PDF readers do.
            return "".join(self.cmap.get(c, chr(c)) for c in raw)
        w = self.width
        return "".join(self.cmap.get(int.from_bytes(raw[i:i + w], "big"), chr(0)) for i in range(0, len(raw) - w + 1, w))


def page_resources(objs, page):
    """The page's /Resources, following inheritance up the page tree."""
    node, seen, res = page, set(), None
    while node is not None and len(seen) < 50:
        res = dict_value(objs, node, b"/Resources")
        if res is not None:
            break
        parent = ref(node, b"/Parent")
        if parent is None or parent in seen:
            break
        seen.add(parent)
        node = objs.get(parent)
    return res or b""


def fonts_from(objs, res, cache, prefix=""):
    """Font resource name -> Font. Form XObject fonts get a prefix so their names cannot collide."""
    fonts = {}
    fdict = dict_value(objs, res, b"/Font") or b""
    for name, num in re.findall(rb"/([^\s/\[\]()<>]+)\s+(\d+)\s+\d+\s+R", fdict):
        num = int(num)
        if num not in cache:
            fobj = objs.get(num, b"")
            two = bool(re.search(rb"/Subtype\s*/Type0\b", fobj))
            tu = ref(fobj, b"/ToUnicode")
            data = stream_bytes(objs.get(tu, b""), "font %d" % num) if tu is not None else None
            if data:
                table, width = parse_cmap(data)
                cache[num] = Font(table, width, two)
            else:
                cache[num] = Font(None, 1, two)
        fonts[prefix + name.decode("latin-1")] = cache[num]
    return fonts


MAX_EXPANDED = 80 * 1024 * 1024


def expand_forms(objs, content, res, fonts, cache, depth=0, active=(), budget=None):
    """Inline Form XObjects (reusable drawing blocks) where they are drawn, so text inside them is checked.
    Each form's font names are prefixed and added to fonts; images stay as Do so scanned pages are recognized."""
    budget = budget if budget is not None else [0]
    xdict = dict_value(objs, res, b"/XObject") or b""
    forms = {}
    for name, num in re.findall(rb"/([^\s/\[\]()<>]+)\s+(\d+)\s+\d+\s+R", xdict):
        obj = objs.get(int(num), b"")
        if re.search(rb"/Subtype\s*/Form\b", obj[:4000]):
            forms[name] = int(num)
    if not forms:
        return content

    def inline(m):
        num = forms.get(m.group(1))
        if num is None:
            return m.group(0)
        if depth >= 12 or num in active or budget[0] > MAX_EXPANDED or out_of_time():
            if num not in active:
                incomplete("drawing blocks are nested too deeply or too large to check", "form %d" % num)
            return b" "
        obj = objs[num]
        body = stream_bytes(obj, "form %d" % num)
        if not body:
            return b" "
        head = obj[:obj.find(b"stream")] if b"stream" in obj else obj
        fres = dict_value(objs, head, b"/Resources")
        fres = res if fres is None else fres
        prefix = "x%d_" % num
        fonts.update(fonts_from(objs, fres, cache, prefix))
        body = re.sub(rb"/([^\s/\[\]()<>]+)(\s+[-+]?\d*\.?\d+\s+Tf)", lambda t: b"/" + prefix.encode() + t.group(1) + t.group(2), body)
        body = expand_forms(objs, body, fres, fonts, cache, depth + 1, active + (num,), budget)
        budget[0] += len(body)
        mx = re.search(rb"/Matrix\s*\[([^\]]*)\]", head)
        cm = (mx.group(1).strip() + b" cm ") if mx else b""
        return b" q " + cm + body + b" Q "

    return re.sub(rb"/([^\s/\[\]()<>]+)\s+Do\b", inline, content)


TOKEN = re.compile(rb"\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>|\[|\]|/[^\s/\[\]()<>]+|[-+]?\d*\.?\d+|[A-Za-z'\"*]+[0-9]?")


def pdf_bytes(tok):
    if tok.startswith(b"("):
        esc = {b"n": b"\n", b"r": b"\r", b"t": b"\t", b"b": b"\b", b"f": b"\f"}
        s = re.sub(rb"\\\r?\n", b"", tok[1:-1])
        return re.sub(rb"\\([0-7]{1,3}|.)", lambda m: bytes([int(m.group(1), 8) & 255]) if m.group(1)[:1].isdigit()
                      else esc.get(m.group(1), m.group(1)), s, flags=re.S)
    hexs = re.sub(rb"\s", b"", tok[1:-1])
    try:
        return bytes.fromhex((hexs + b"0" * (len(hexs) % 2)).decode())
    except ValueError:
        return b""


def pdf_string(tok):
    return pdf_bytes(tok).decode("latin-1")


MEDIABOX = re.compile(rb"/MediaBox\s*\[\s*([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)")


def scan_pdf(path):
    with open(path, "rb") as fh:
        data = fh.read(MAX_FILE_BYTES + 1)
    if len(data) > MAX_FILE_BYTES:
        incomplete("file is larger than this check reads (300 MB)", "whole file")
        data = data[:MAX_FILE_BYTES]
    if re.search(rb"/Encrypt\s+\d+\s+\d+\s+R", data):
        incomplete("the PDF is encrypted, so its text cannot be read directly", "whole file")
    objs = pdf_objects(data)
    font_cache, pages = {}, 0
    for num, obj in objs.items():
        if out_of_time():
            incomplete("the file took too long to check", "pages after object %d" % num)
            break
        if re.search(rb"/Type\s*/Page\b", obj):
            pages += 1
            where = "page object %d" % num
            box = MEDIABOX.search(obj) or MEDIABOX.search(data)  # pages may inherit it from their parent
            box = tuple(float(v) for v in box.groups()) if box else (0.0, 0.0, 612.0, 792.0)
            refs = re.search(rb"/Contents\s*(\[[^\]]*\]|\d+\s+\d+\s+R)", obj)
            chunks = [stream_bytes(objs.get(int(n), b""), where) for n in re.findall(rb"(\d+)\s+\d+\s+R", refs.group(1))] if refs else []
            content = b"\n".join(c for c in chunks if c)
            res = page_resources(objs, obj)
            fonts = fonts_from(objs, res, font_cache)
            content = expand_forms(objs, content, res, fonts, font_cache)
            scan_page(content, where, box, fonts)
        for key in (rb"/Contents", rb"/Subject", rb"/Title", rb"/Keywords", rb"/Author", rb"/Creator", rb"/Producer"):
            if re.search(rb"/Annot\b|/Subtype\s*/(Text|FreeText|Popup)", obj) or key != rb"/Contents":
                for m in re.finditer(re.escape(key) + rb"\s*(\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>)", obj):
                    text = pdf_string(m.group(1))
                    if AI_DIRECTED.search(text):
                        kind = "annotation addressed to an AI" if key == rb"/Contents" else "document properties text addressed to an AI"
                        report(kind, "object %d" % num, text)
    xmp = re.search(rb"<x:xmpmeta.*?</x:xmpmeta>", data[:50_000_000], re.S)
    if xmp and AI_DIRECTED.search(xmp.group(0).decode("utf-8", "ignore")):
        report("document properties text addressed to an AI", "XMP metadata", re.sub(r"<[^>]+>", " ", xmp.group(0).decode("utf-8", "ignore")))
    if pages == 0:
        incomplete("no pages could be found (the file may be damaged or use a structure this check cannot read)", "whole file")
    elif TEXT_STATS["readable"] == 0 and TEXT_STATS["unreadable"] == 0 and not any(
            re.search(rb"/Type\s*/Font\b", o[:3000]) for o in objs.values()) and any(
            re.search(rb"/Subtype\s*/Image\b", o[:3000]) for o in objs.values()):
        NOTES.append("This PDF has no text layer (its pages are images, as in a scan), so there is no hidden text "
                     "for this check to read. Text inside images is not checked.")
    elif TEXT_STATS["readable"] == 0 and not FINDINGS:
        incomplete("no readable text was found (the file may be scanned images or use fonts this check cannot decode)", "whole file")
    elif TEXT_STATS["unreadable"] * 5 >= TEXT_STATS["readable"] + TEXT_STATS["unreadable"]:
        incomplete("some text uses fonts this check cannot decode", "%d text run(s)" % TEXT_STATS["unreadable"])


def mul(a, b):
    """Multiply two PDF matrices [a b c d e f]."""
    return [a[0] * b[0] + a[1] * b[2], a[0] * b[1] + a[1] * b[3],
            a[2] * b[0] + a[3] * b[2], a[2] * b[1] + a[3] * b[3],
            a[4] * b[0] + a[5] * b[2] + b[4], a[4] * b[1] + a[5] * b[3] + b[5]]


def device_color(space, nums):
    """Return an RGB fill for the device color spaces; None when the color cannot be known."""
    if space == "DeviceGray" and nums:
        return (nums[-1],) * 3
    if space == "DeviceRGB" and len(nums) >= 3:
        return tuple(nums[-3:])
    if space == "DeviceCMYK" and len(nums) >= 4:
        c, m_, y, k = nums[-4:]
        return ((1 - c) * (1 - k), (1 - m_) * (1 - k), (1 - y) * (1 - k))
    return None


def readable(s):
    """False for strings in an embedded font encoding, which read as control characters."""
    return sum(1 for c in s if c < " " or chr(0x7F) <= c < chr(0xA0)) * 5 < len(s)


TEXT_STATS = {"readable": 0, "unreadable": 0}


def scan_page(content, where, box, fonts=None):
    fonts = fonts or {}
    font = Font()
    x0, y0, x1, y1 = box
    # Graphics state: fill color, render mode, font size, transform, transparency, color space.
    fill, mode, size, ctm, soft, space = (0.0, 0.0, 0.0), 0, 12.0, [1, 0, 0, 1, 0, 0], False, "DeviceGray"
    tm, tlm, leading = [1, 0, 0, 1, 0, 0], [1, 0, 0, 1, 0, 0], 0.0
    stack, operands, texts, rects, pending, path = [], [], [], [], [], []
    has_image = False
    for tok in TOKEN.findall(content):
        if tok[:1] in b"(<[/]" or re.match(rb"[-+]?\d*\.?\d+$", tok):
            operands.append(tok)
            continue
        op, nums = tok.decode("latin-1"), []
        for o in operands:
            try:
                nums.append(float(o))
            except ValueError:
                pass
        names = [o[1:].decode("latin-1") for o in operands if o[:1] == b"/"]
        if op == "q":
            stack.append((fill, mode, size, ctm, soft, space, font))
        elif op == "Q" and stack:
            fill, mode, size, ctm, soft, space, font = stack.pop()
        elif op == "cm" and len(nums) >= 6:
            ctm = mul(nums[-6:], ctm)
        elif op == "gs":
            soft = True  # may set transparency or a blend mode; shapes drawn now may not hide text
        elif op in ("rg", "g", "k"):
            space = {"rg": "DeviceRGB", "g": "DeviceGray", "k": "DeviceCMYK"}[op]
            fill = device_color(space, nums)
        elif op == "cs":
            space = names[-1] if names else ""
            fill = (0.0, 0.0, 0.0) if space in ("DeviceGray", "DeviceRGB", "DeviceCMYK") else None
        elif op in ("sc", "scn"):
            fill = None if names else device_color(space, nums)
        elif op == "Tr" and nums:
            mode = int(nums[-1])
        elif op == "Tf" and nums:
            size = nums[-1]
            font = fonts.get(names[-1], Font()) if names else Font()
        elif op == "TL" and nums:
            leading = nums[-1]
        elif op == "BT":
            tm, tlm = [1, 0, 0, 1, 0, 0], [1, 0, 0, 1, 0, 0]
        elif op == "Tm" and len(nums) >= 6:
            tm = tlm = nums[-6:]
        elif op in ("Td", "TD") and len(nums) >= 2:
            if op == "TD":
                leading = -nums[-1]
            tm = tlm = mul([1, 0, 0, 1, nums[-2], nums[-1]], tlm)
        elif op in ("T*", "'", '"'):
            tm = tlm = mul([1, 0, 0, 1, 0, -leading], tlm)
        elif op == "re" and len(nums) >= 4:
            rx, ry, rw, rh = nums[-4:]
            pts = [(px * ctm[0] + py * ctm[2] + ctm[4], px * ctm[1] + py * ctm[3] + ctm[5])
                   for px, py in ((rx, ry), (rx + rw, ry), (rx, ry + rh), (rx + rw, ry + rh))]
            xs, ys = [q[0] for q in pts], [q[1] for q in pts]
            pending.append((min(xs), min(ys), max(xs), max(ys)))
        elif op in ("m", "l", "c", "v", "y") and len(nums) >= 2:
            for px, py in zip(nums[::2], nums[1::2]):
                path.append((px * ctm[0] + py * ctm[2] + ctm[4], px * ctm[1] + py * ctm[3] + ctm[5]))
        elif op in ("f", "F", "f*", "b", "B", "b*", "B*"):
            rects.extend((fill, r, len(texts), soft) for r in pending)
            if path:  # a drawn shape: counts as a background, never as a cover (its outline is unknown)
                xs, ys = [q[0] for q in path], [q[1] for q in path]
                rects.append((fill, (min(xs), min(ys), max(xs), max(ys)), len(texts), True))
            pending, path = [], []
        elif op in ("n", "S", "s"):
            pending, path = [], []  # a clipping path or an outline, not a filled shape
        elif op in ("Do", "sh", "BI"):
            has_image = True
        if op in ("Tj", "TJ", "'", '"'):
            parts = []
            for o in operands:
                if o[:1] in b"(<":
                    parts.append(font.decode(pdf_bytes(o)))
                elif op == "TJ" and o[:1] not in b"[]/" and float(o) < -200:
                    parts.append(" ")  # a wide gap inside a TJ array is a word space
            s = "".join(parts)
            if s.strip():
                TEXT_STATS["readable" if readable(s) else "unreadable"] += 1
            if s and readable(s):
                trm = mul(tm, ctm)
                scale = (trm[2] ** 2 + trm[3] ** 2) ** 0.5 or 1
                texts.append((s, fill, mode, abs(size) * scale, trm[4], trm[5]))  # mirrored text has a negative size
        operands = []

    def lum(rgb):
        return luminance("%02x%02x%02x" % tuple(int(max(0, min(1, c)) * 255) for c in rgb))

    def covers(r, x, y, tsize):
        bx0, by0, bx1, by1 = r
        # Thin rules and underlines are not covers: the shape must be about as tall as the text.
        return bx1 - bx0 >= tsize and by1 - by0 >= tsize * 0.6 and bx0 <= x + 1 <= bx1 and by0 <= y + tsize * 0.3 <= by1

    for i, (s, color, tmode, tsize, x, y) in enumerate(texts):
        under = [r for r in rects if r[2] <= i and covers(r[1], x, y, tsize)]
        over = [r for r in rects if r[2] > i and not r[3] and covers(r[1], x, y, tsize)]
        group = int(y // 50)  # judge nearby lines together
        if tmode in (3, 7):
            # Scanned pages carry an invisible text layer over the page image; that is normal.
            if not has_image or AI_DIRECTED.search(s):
                hide("invisible text (render mode %d)" % tmode, where, s, group)
        elif tsize < 4:
            hide("tiny text (%.1f pt)" % tsize, where, s, group)
        elif x > x1 or y > y1 or y + tsize < y0 or x + len(s.strip()) * tsize * 0.45 < x0:
            # Off the page only when the line would be mostly out of view, not when a cell's text
            # starts a few points past the edge, as spreadsheet exports often do.
            hide("text placed off the page", where, s, group)
        elif over:
            hide("text covered by a shape", where, s, group)
        else:
            bg = under[-1][0] if under else (1.0, 1.0, 1.0)
            if color is not None and bg is not None:
                la, lb = lum(color), lum(bg)
                ratio = (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
                # Images and gradients can sit behind text, so light text on such a page must
                # also read as an instruction before it is reported.
                # Printer's marks in faint small type sit in the top and bottom margins.
                margin = (y < y0 + 50 or y > y1 - 50) and tsize <= 7
                if ratio < 1.6 and ((not has_image and not margin) or AI_DIRECTED.search(s)):
                    hide("text the same color as its background", where, s, group)
        scan_unicode(s, where)


# ---------------------------------------------------------------- main
NOT_CHECKED = ("Hidden Ink Check could not fully check this file. Do not treat it as checked; "
               "the full Hidden Ink scanner (https://hiddenink.io) reads more file types.")


def main(argv):
    STARTED[0] = time.monotonic()
    if len(argv) != 2:
        print("usage: python3 hidden_ink_check.py FILE.docx|FILE.pdf")
        return 2
    path = argv[1]
    try:
        with open(path, "rb") as fh:
            head = fh.read(1024)
        if b"%PDF-" in head:
            scan_pdf(path)
        elif head.startswith(b"PK"):
            scan_docx(path)
        else:
            print("Not a .docx or .pdf file: " + path)
            return 2
        flush_hidden()
    except Exception as exc:  # report, never crash silently
        flush_hidden()
        incomplete("the file could not be read (%s)" % exc.__class__.__name__, "whole file")
    for kind, where, text in FINDINGS:
        print("FOUND | %s | %s | %s" % (kind, where, text))
    for reason, where in INCOMPLETE:
        print("NOT CHECKED | %s | %s" % (reason, where))
    if FINDINGS:
        print("Hidden Ink Check found %d item(s) a reader may not see." % len(FINDINGS))
    if INCOMPLETE:
        print(NOT_CHECKED)
    if FINDINGS:
        return 1
    if INCOMPLETE:
        return 2
    for note in NOTES:
        print("NOTE | " + note)
    print("No hidden text found by Hidden Ink Check.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
```
