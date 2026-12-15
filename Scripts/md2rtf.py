#!/usr/bin/env python3
"""Converts the project's simple Markdown docs to RTF (via HTML and macOS textutil) for the DMG."""
import html, re, subprocess, sys

def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<b>\1</b>", text)
    text = re.sub(r"(?<![*\w])\*([^*]+)\*(?!\w)", r"<i>\1</i>", text)
    return text

def convert(lines):
    out, para, in_list, in_code, table = [], [], None, False, []
    def flush():
        nonlocal para, in_list, table
        if para: out.append("<p>" + inline(" ".join(para)) + "</p>"); para = []
        if in_list: out.append(f"</{in_list}>"); in_list = None
        if table:
            rows = [r for r in table if not re.match(r"^\|[\s:|-]+\|$", r)]
            out.append('<table border="1" cellpadding="4" cellspacing="0">')
            for i, row in enumerate(rows):
                cells = [c.strip() for c in row.strip("|").split("|")]
                tag = "th" if i == 0 else "td"
                out.append("<tr>" + "".join(f"<{tag}>{inline(c)}</{tag}>" for c in cells) + "</tr>")
            out.append("</table>"); table = []
    for raw in lines:
        line = raw.rstrip("\n")
        if line.startswith("    ") and not in_list and not para:
            out.append("<pre>" + html.escape(line[4:]) + "</pre>"); continue
        if line.startswith("|"): table.append(line); continue
        m = re.match(r"^(#{1,3}) (.*)", line)
        if m:
            flush(); n = len(m.group(1)); out.append(f"<h{n}>{inline(m.group(2))}</h{n}>"); continue
        m = re.match(r"^\s*(?:[-*]|(\d+)\.) (.*)", line)
        if m:
            kind = "ol" if m.group(1) else "ul"
            if para: out.append("<p>" + inline(" ".join(para)) + "</p>"); para = []
            if in_list != kind:
                if in_list: out.append(f"</{in_list}>")
                out.append(f"<{kind}>"); in_list = kind
            out.append("<li>" + inline(m.group(2)) + "</li>"); continue
        if not line.strip(): flush(); continue
        if in_list and line.startswith("   "):
            out[-1] = out[-1][:-5] + " " + inline(line.strip()) + "</li>"; continue
        para.append(line.strip())
    flush()
    return "\n".join(out)

src, dst = sys.argv[1], sys.argv[2]
body = convert(open(src, encoding="utf-8").readlines())
page = f"""<html><head><meta charset="utf-8"><style>
body {{ font-family: -apple-system, Helvetica Neue; font-size: 13px; line-height: 1.4; }}
h1 {{ font-size: 22px; }} h2 {{ font-size: 16px; margin-top: 18px; }} h3 {{ font-size: 14px; }}
code, pre {{ font-family: Menlo; font-size: 12px; }}
</style></head><body>{body}</body></html>"""
subprocess.run(["textutil", "-stdin", "-format", "html", "-convert", "rtf", "-inputencoding", "UTF-8", "-output", dst],
               input=page.encode("utf-8"), check=True)
