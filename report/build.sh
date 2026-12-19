#!/usr/bin/env bash
# Сборка отчёта из README.md: DOCX + LaTeX (.tex) + PDF (при наличии xelatex).
#
# В отчёт попадает всё, что в README.md начинается со строки "# Отчёт.";
# текст задания выше неё отбрасывается автоматически.
#
# Запуск:  bash report/build.sh   (из любого каталога)
# Результат: report/out/otchet.docx, report/out/otchet.tex, report/out/otchet.pdf
set -euo pipefail

REPORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$REPORT_DIR")"
OUT_DIR="$REPORT_DIR/out"
REF="$REPORT_DIR/reference.docx"
TMP_MD="$REPO_ROOT/.report-build.tmp.md"
trap 'rm -f "$TMP_MD"' EXIT

cd "$REPO_ROOT"

# pandoc и пользовательский TeX Live могли быть поставлены в ~/.local/bin
if ! command -v pandoc >/dev/null 2>&1 && [ -x "$HOME/.local/bin/pandoc" ]; then
  export PATH="$HOME/.local/bin:$PATH"
fi
for d in "$HOME"/texlive/*/bin/*; do
  [ -d "$d" ] && export PATH="$d:$PATH"
done
command -v pandoc >/dev/null 2>&1 || {
  echo "ОШИБКА: pandoc не найден. См. report/README.md (установка без sudo)." >&2
  exit 1
}
command -v python3 >/dev/null 2>&1 || { echo "ОШИБКА: нужен python3." >&2; exit 1; }

grep -q '^# Отчёт' README.md || {
  echo "ОШИБКА: в README.md не найдена строка начала отчёта '# Отчёт.'" >&2
  exit 1
}

mkdir -p "$OUT_DIR"

# --- reference.docx с оформлением отчёта (создаётся при первом запуске) ---
if [ ! -s "$REF" ]; then
  pandoc --print-default-data-file reference.docx > "$REF"
  python3 "$REPORT_DIR/patch_reference.py" "$REF"
fi

# --- титульный блок + тело отчёта из README (задание отсекается) ---
{
  printf '%s\n' \
    '---' \
    'title: "Отчёт по лабораторной работе"' \
    'subtitle: "Параллельная оптимизация программы для суперкомпьютера Polus"' \
    'author: "Выполнил: Рябцев Роман, студент группы 327"' \
    '---'
  printf '\n'
  awk '/^# Отчёт\./{f=1; next} f' README.md
} > "$TMP_MD"

# --- картинки получают ширину 7.5 см, чтобы не вылезать за поля страницы ---
python3 - "$TMP_MD" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = re.sub(r'!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)(?!\s*\{)',
           r'![\1](\2){width=7.5cm}', s)
open(p, "w", encoding="utf-8").write(s)
PY

# --- DOCX ---
pandoc "$TMP_MD" \
  --from=markdown-implicit_figures \
  --resource-path="$REPO_ROOT" \
  --reference-doc="$REF" \
  --output="$OUT_DIR/otchet.docx"

# Таблицы с рисунками растягиваем на всю ширину текста (9355 twips для A4
# с полями 3/1.5/2/2 см): иначе колонки уже картинок и те «поезжают».
python3 - "$OUT_DIR/otchet.docx" <<'PY'
import re, sys, zipfile
p = sys.argv[1]
TEXT_W = 9355
zin = zipfile.ZipFile(p)
items = {n: zin.read(n) for n in zin.namelist()}
zin.close()
d = items["word/document.xml"].decode("utf-8")

def fix_table(m):
    t = m.group(0)
    n = len(re.findall(r"<w:gridCol\b", t))
    if n == 0:
        return t
    each = TEXT_W // n
    grid = "<w:tblGrid>" + "".join('<w:gridCol w:w="%d" />' % each for _ in range(n)) + "</w:tblGrid>"
    t = re.sub(r"<w:tblGrid>.*?</w:tblGrid>", grid, t, count=1, flags=re.S)
    if "<w:tblW" in t:
        t = re.sub(r"<w:tblW[^>]*/>", '<w:tblW w:type="dxa" w:w="%d" />' % (each * n), t, count=1)
    else:
        t = t.replace("<w:tblLayout", '<w:tblW w:type="dxa" w:w="%d" /><w:tblLayout' % (each * n), 1)
    if "<w:tblLayout" in t:
        t = re.sub(r"<w:tblLayout[^>]*/>", '<w:tblLayout w:type="fixed" />', t, count=1)
    return t

d = re.sub(r"<w:tbl>.*?</w:tbl>", fix_table, d, flags=re.S)
items["word/document.xml"] = d.encode("utf-8")
zout = zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED)
for name, data in items.items():
    zout.writestr(name, data)
zout.close()
PY

# --- LaTeX (.tex всегда; PDF — если найден xelatex/lualatex) ---
PDF_ENGINE=""
command -v xelatex >/dev/null 2>&1 && PDF_ENGINE=xelatex
[ -z "$PDF_ENGINE" ] && command -v lualatex >/dev/null 2>&1 && PDF_ENGINE=lualatex

pandoc "$TMP_MD" \
  --from=markdown-implicit_figures \
  --resource-path="$REPO_ROOT" \
  --pdf-engine="${PDF_ENGINE:-xelatex}" \
  -V fontsize=14pt \
  -V mainfont="Times New Roman" \
  -V header-includes='\usepackage{indentfirst}\usepackage[paper=a4paper,left=3cm,right=1.5cm,top=2cm,bottom=2cm,footskip=1.25cm]{geometry}\linespread{1.5}\selectfont\setlength{\parindent}{1.25cm}\setlength{\parskip}{0pt}\setlength{\emergencystretch}{3em}' \
  -s -o "$OUT_DIR/otchet.tex"

# пути к картинкам делаем относительными от каталога report/out/ (нужен
# двойной подъём: report/out -> report -> корень репозитория); pandoc может
# записать ./src, ../src или src — нормализуем всё к ../../src и ../../experiments;
# опцию alt={...} убираем (graphicx её не знает)
python3 - "$OUT_DIR/otchet.tex" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s2 = re.sub(r'(\\includegraphics(?:\[[^\]]*\])?\{)(?:\.\./|\./)*(src/|experiments/|scratch/)',
            r'\1../../\2', s)
s2 = re.sub(r',alt=\{[^}]*\}', '', s2)
# убираем линии booktabs вокруг таблиц-рисунков (в отчёте только рисунки)
s2 = "\n".join(ln for ln in s2.split("\n") if not re.match(r'^\s*\\(top|mid|bottom)rule', ln))
# блоки кода: 9pt моноширинным, плотный интервал как в редакторе
# (linespread=1 внутри группы перекрывает document-wide 1.5),
# серый фон — через framed/snugshade (у pandoc Shaded по умолчанию пустой)
s2 = s2.replace("\\newenvironment{Shaded}{}{}",
                "\\usepackage{framed}\n"
                "\\definecolor{shadecolor}{gray}{0.90}\n"
                "\\newenvironment{Shaded}{\\begin{snugshade}}{\\end{snugshade}}")
s2 = s2.replace("\\begin{Shaded}",
                "\\begingroup\\linespread{1}\\fontsize{9}{10.5}\\selectfont\\begin{Shaded}")
s2 = s2.replace("\\end{Shaded}", "\\end{Shaded}\\endgroup")
open(p, "w", encoding="utf-8").write(s2)
PY

if [ -n "$PDF_ENGINE" ]; then
  if (cd "$OUT_DIR" && \
      "$PDF_ENGINE" -interaction=nonstopmode -halt-on-error otchet.tex > .texlog.txt 2>&1 && \
      "$PDF_ENGINE" -interaction=nonstopmode -halt-on-error otchet.tex >> .texlog.txt 2>&1); then
    rm -f "$OUT_DIR/otchet.aux" "$OUT_DIR/otchet.log" "$OUT_DIR/otchet.out" "$OUT_DIR/.texlog.txt"
    echo "Готово: $OUT_DIR/otchet.docx, $OUT_DIR/otchet.tex, $OUT_DIR/otchet.pdf ($PDF_ENGINE)"
  else
    echo "ОШИБКА компиляции PDF — см. $OUT_DIR/.texlog.txt" >&2
    tail -30 "$OUT_DIR/.texlog.txt" 2>/dev/null || true
    exit 1
  fi
else
  echo "Готово: $OUT_DIR/otchet.docx, $OUT_DIR/otchet.tex"
  echo "ВНИМАНИЕ: xelatex/lualatex не найден — PDF не собран (установка: см. report/README.md)."
fi