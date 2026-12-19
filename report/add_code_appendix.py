#!/usr/bin/env python3
"""Генерация раздела «Приложение. Листинги программ» в README.md.

Для каждого этапа разработки берёт main.c из соответствующей git-ветки,
нумерует строки и вставляет листинги в README.md между маркерами
CODE-APPENDIX:START/END (раздел вставляется перед «# Часть 2.»).

Скрипт идемпотентен: повторный запуск заменяет существующий раздел.
Запуск: python3 report/add_code_appendix.py   (из любого каталога)
"""
import os
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
README = os.path.join(REPO, "README.md")
START = "<!-- CODE-APPENDIX:START -->"
END = "<!-- CODE-APPENDIX:END -->"

# (название этапа, ветка) — в порядке разделов «Ход работы» отчёта
STAGES = [
    ("Исходная последовательная версия", "main", "main.c"),
    ("Простая оптимизация (simple-optimize)", "reis-simple-optimize", "main.c"),
    ("Параллелизм по гиперплоскостям (omp-hyperplane)", "reis-omp-hyperplane", "main.c"),
    ("Снижение расходов на создание нитей (omp-hyperplane-thread-init)",
     "reis-hyperplane-thread-init", "main.c"),
    ("Раскладка массива по гиперплоскостям (omp-hyperplane-lauout-change-test)",
     "reis-omp-hyperplane-lauout-change-test", "main.c"),
    ("Директива tasks (omp-hyperplane-tasks)", "reis-omp-hyperplane-tasks", "main.c"),
    ("Параллелизм по k-слоям (MPI)", "reis-mpi-1-my", "my-mpi/main.c"),
]


def get_code(branch, path="main.c"):
    r = subprocess.run(["git", "show", f"{branch}:{path}"], cwd=REPO,
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"ОШИБКА: не удалось получить {branch}:main.c: {r.stderr.strip()}")
    return r.stdout


def numbered(code):
    lines = code.split("\n")
    while lines and lines[-1] == "":
        lines.pop()
    width = max(3, len(str(len(lines))))
    return "\n".join(f"{i + 1:>{width}} | {ln}" for i, ln in enumerate(lines))


def build_section():
    parts = [
        START,
        "# Приложение. Листинги программ",
        "",
        "Листинги `main.c` из веток разработки — в порядке этапов из «Хода работы».",
        "",
    ]
    for title, branch, path in STAGES:
        parts += [
            f"## {title} — ветка `{branch}`",
            "",
            "```c",
            numbered(get_code(branch, path)),
            "```",
            "",
        ]
    parts.append(END)
    return "\n".join(parts) + "\n"


def main():
    s = open(README, encoding="utf-8").read()
    section = build_section()
    if START in s and END in s:
        a, b = s.index(START), s.index(END) + len(END)
        s = s[:a] + section + s[b:]
        action = "заменён"
    else:
        marker = "# Часть 2."
        if marker not in s:
            sys.exit("ОШИБКА: в README.md нет строки '# Часть 2.' и маркеров раздела")
        i = s.index(marker)
        s = s[:i] + section + "\n" + s[i:]
        action = "вставлен"
    open(README, "w", encoding="utf-8").write(s)
    print(f"Раздел «Приложение. Листинги программ» {action} в README.md")


if __name__ == "__main__":
    main()