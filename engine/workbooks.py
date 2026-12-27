"""Offline XLSX serialization of the native statistics CSV snapshots.

Only the private worker directory is writable here. Cells from sample and gate
names are always text. No external links, formulas or user-provided file paths.
"""
import csv
from math import isfinite
import re
from unicodedata import east_asian_width
from xml.sax.saxutils import escape, quoteattr
from zipfile import ZipFile, ZIP_DEFLATED

from .fcs import AnalysisError

MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
PKG = "http://schemas.openxmlformats.org/package/2006/relationships"
MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml."
TEXT = {"sample", "sample_id", "population", "parent", "grandparent", "strategy", "status",
        "channel", "marker", "reference", "reference_status", "graph_scale"}
INT = {"count", "reference_count", "intersection", "graph_bins"}
CLEAN = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]")


def sheet_names(names):
    used = {"history"}
    for name in names:
        base = re.sub(r'[\[\]:*?/\\<>|"\r\n\t]', "_", CLEAN.sub("", name)).strip(" .'") or "Table"
        n, tail = 1, ""
        while True:
            text = base.encode("utf-16-le")[:2*(31-len(tail))].decode("utf-16-le", "ignore")
            label = text.rstrip(" .'") + tail
            if label.casefold() not in used:
                break
            n += 1
            tail = f" ({n})"
        used.add(label.casefold())
        yield label


def col(i):
    name = ""
    while i:
        i, rem = divmod(i-1,26)
        name = chr(65+rem)+name
    return name


def text_cell(address, value, style):
    value = CLEAN.sub("",value)
    if len(value.encode("utf-16-le")) > 65534:
        raise AnalysisError("Excel 单元格文本过长")
    value = re.sub(r"_(?=x[0-9A-Fa-f]{4}_)", "_x005F_",value)
    return f'<c r="{address}" s="{style}" t="inlineStr"><is><t xml:space="preserve">{escape(value)}</t></is></c>'


def sheet(file, source):
    def write(text):
        file.write(text.encode("utf-8"))

    with source.open(encoding="utf-8-sig",newline="") as stream:
        reader = csv.reader(stream)
        headers = next(reader)
        if len(headers) > 16384:
            raise AnalysisError("超过 Excel 列数限制，请减少参照门或指标")
        widths = [min(100, max(15,len(key)+5)) for key in headers]
        last = col(len(headers))
        count = 1
        for cells in reader:
            count += 1
            if count > 1048576 or len(cells) != len(headers):
                raise AnalysisError("Excel 表格行数或列数无效")
            for j,value in enumerate(cells):
                if headers[j].split(" · ", 1)[0] in TEXT:
                    size = sum(2 if east_asian_width(c) in "WF" else 1 for c in value)
                    widths[j] = max(widths[j],min(65,size+4))
        end = f"{last}{count}"
        write(f'<worksheet xmlns="{MAIN}"><dimension ref="A1:{end}"/><sheetViews><sheetView workbookViewId="0" showGridLines="0">'
              '<pane xSplit="1" ySplit="1" topLeftCell="B2" activePane="bottomRight" state="frozen"/>'
              '</sheetView></sheetViews><cols>')
        for j,width in enumerate(widths,1):
            write(f'<col min="{j}" max="{j}" width="{width}" customWidth="1"/>')
        write('</cols><sheetData><row r="1" ht="26" customHeight="1">')
        for j,key in enumerate(headers,1):
            write(text_cell(col(j)+"1",key,1))
        write('</row>')
        stream.seek(0)
        reader = csv.reader(stream)
        next(reader)
        for i,cells in enumerate(reader,2):
            write(f'<row r="{i}" ht="18" customHeight="1">')
            style = 2 + (i % 2)*3
            for j,(key,value) in enumerate(zip(headers,cells),1):
                if not value:
                    continue
                address = col(j)+str(i)
                key = key.split(" · ", 1)[0]
                if key in TEXT:
                    # Undo CSV-only formula protection. inlineStr cannot execute.
                    if value.startswith("'") and value[1:].lstrip().startswith(("=","+","-","@")):
                        value = value[1:]
                    write(text_cell(address,value,style))
                else:
                    number = float(value)
                    if not isfinite(number):
                        raise AnalysisError("Excel 数值无效")
                    fmt = style + (1 if key in INT else 2)
                    write(f'<c r="{address}" s="{fmt}"><v>{number}</v></c>')
            write('</row>')
        write(f'</sheetData><autoFilter ref="A1:{end}"/></worksheet>')


def styles():
    formats = "".join(f'<xf numFmtId="{num}" fontId="0" fillId="{fill}" borderId="0" xfId="0" applyNumberFormat="1" applyFill="1"/>'
                      for fill in (0,3) for num in (0,3,4))
    return f"""<styleSheet xmlns="{MAIN}">
<fonts count="2"><font><sz val="10"/><name val="Calibri"/></font><font><b/><sz val="10"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font></fonts>
<fills count="4"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>
<fill><patternFill patternType="solid"><fgColor rgb="FF075947"/><bgColor indexed="64"/></patternFill></fill>
<fill><patternFill patternType="solid"><fgColor rgb="FFEEF6F3"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="8"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
<xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment vertical="center"/></xf>
{formats}</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>"""


def workbook(path, items):
    with ZipFile(path,"x",compression=ZIP_DEFLATED) as book:
        types = [f'<Override PartName="/xl/{part}.xml" ContentType="{MIME}{kind}+xml"/>'
                 for part,kind in [("workbook","sheet.main"),("styles","styles")]]
        rels = [f'<Relationship Id="styles" Type="{REL}/styles" Target="styles.xml"/>']
        entries = []
        for i,(name,source) in enumerate(items,1):
            part = f"worksheets/sheet{i}.xml"
            types.append(f'<Override PartName="/xl/{part}" ContentType="{MIME}worksheet+xml"/>')
            entries.append(f'<sheet name={quoteattr(name)} sheetId="{i}" r:id="rId{i}"/>')
            rels.append(f'<Relationship Id="rId{i}" Type="{REL}/worksheet" Target="{part}"/>')
            with book.open("xl/"+part,"w") as output:
                sheet(output,source)
        book.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                      '<Default Extension="xml" ContentType="application/xml"/>'+"".join(types)+"</Types>")
        book.writestr("_rels/.rels",f'<Relationships xmlns="{PKG}"><Relationship Id="rId1" Type="{REL}/officeDocument" Target="xl/workbook.xml"/></Relationships>')
        book.writestr("xl/_rels/workbook.xml.rels",f'<Relationships xmlns="{PKG}">{"".join(rels)}</Relationships>')
        book.writestr("xl/styles.xml",styles())
        book.writestr("xl/workbook.xml",f'<workbook xmlns="{MAIN}" xmlns:r="{REL}"><bookViews><workbookView activeTab="0"/></bookViews><sheets>{"".join(entries)}</sheets></workbook>')


def export(directory, names, separate):
    if not names or not all(isinstance(n,str) for n in names):
        raise AnalysisError("请选择要导出的统计表")
    target = directory/"excel"
    target.mkdir()
    items = [(name,directory/f"table-{i}.csv") for i,name in enumerate(sheet_names(names))]
    if separate:
        for i,item in enumerate(items,1):
            workbook(target/f"{i:02d} {item[0]}.xlsx",[item])
    else:
        workbook(target/"Statistics.xlsx",items)
    return {}
