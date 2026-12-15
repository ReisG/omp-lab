# Сборка отчёта

Источник отчёта — `README.md` в корне репозитория. В отчёт попадает всё,
что начинается со строки `# Отчёт.`; текст задания выше неё отбрасывается
автоматически (см. `build.sh`).

## Сборка

```bash
bash report/build.sh
```

Результаты в `report/out/`:

- `otchet.docx` — версия для Word;
- `otchet.tex` — исходник LaTeX (компилируется из каталога `report/out/`);
- `otchet.pdf` — скомпилированный PDF.

Нужны `pandoc`, `python3` и движок LaTeX (`lualatex` или `xelatex`).

### Установка pandoc (один раз, без sudo)

```bash
TAG=$(curl -sL https://api.github.com/repos/jgm/pandoc/releases/latest \
  | grep -o '"tag_name":[^,]*' | head -1 | sed 's/[^0-9.]//g')
curl -sL "https://github.com/jgm/pandoc/releases/download/${TAG}/pandoc-${TAG}-linux-amd64.tar.gz" \
  -o /tmp/pandoc.tar.gz
tar -xzf /tmp/pandoc.tar.gz -C /tmp
mkdir -p ~/.local/bin
install -m 755 "/tmp/pandoc-${TAG}/bin/pandoc" ~/.local/bin/pandoc
```

### TeX для PDF (уже установлен; переустановка без sudo)

Пакеты загружаются из apt-репозитория Ubuntu и раскладываются в `~/texmf`
(стандартный TEXMFHOME — kpathsea находит их без переменных окружения).
Компиляция — системным `lualatex` (формат уже собран; fontspec/unicode-math
грузятся из `~/texmf`).

Если окружение потерялось:

```bash
mkdir -p /tmp/debs && cd /tmp/debs
apt-get download texlive-latex-recommended texlive-luatex texlive-plain-generic
mkdir -p ~/texlocal
for d in *.deb; do dpkg-deb -x "$d" ~/texlocal; done
mkdir -p ~/texmf
cp -a ~/texlocal/usr/share/texlive/texmf-dist/tex \
      ~/texlocal/usr/share/texlive/texmf-dist/fonts \
      ~/texlocal/usr/share/texlive/texmf-dist/scripts ~/texmf/
mktexlsr ~/texmf
```

Шрифт Times New Roman для PDF берётся из Windows: `times*.ttf` из
`C:\Windows\Fonts` лежат в `~/.local/share/fonts` (после добавления файлов —
`fc-cache -f`). Математический шрифт Latin Modern Math уже есть в системе.

## Оформление DOCX

Задаётся `report/reference.docx` (создаётся при первом запуске из
`patch_reference.py`):

- Times New Roman 14 pt, полуторный интервал, выравнивание по ширине,
  красная строка 1.25 см;
- заголовки чёрные жирные (H1 — 16 pt, H2+ — 14 pt);
- страница A4, поля: левое 3 см, правое 1.5 см, верх/низ 2 см;
- номера страниц внизу по центру;
- таблицы с рисунками растягиваются на всю ширину текста, картинки — 7.5 см.

Математика `$...$` / `$$...$$` превращается в нативные формулы Word
(в PDF — формулы LuaLaTeX/unicode-math).

Чтобы поменять стиль — поправь `patch_reference.py`, удали `reference.docx`
и пересобери.

## Приложение. Листинги программ

`report/add_code_appendix.py` вытаскивает `main.c` из веток-этапов разработки
и вставляет нумерованные листинги в `README.md` между маркерами
`CODE-APPENDIX` (раздел вставляется перед «# Часть 2»). Скрипт идемпотентен —
повторный запуск заменяет старый раздел:

```bash
python3 report/add_code_appendix.py
bash report/build.sh
```

В Word блоки кода идут стилем `SourceCode` (Consolas 9 pt, серый фон),
в PDF — окружение Shaded/Highlighting тем же кеглем.

## Вторая часть отчёта (MPI)

1. Допиши разделы в `README.md` после строки `# Отчёт.` — заглука
   `# Часть 2. Параллельная версия на MPI` уже добавлена в конец файла.
2. Перезапусти `bash report/build.sh` — DOCX/TEX/PDF пересоберутся целиком.