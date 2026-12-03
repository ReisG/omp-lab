#!/bin/bash
# Usage: ./runner.sh [experiment_name]
# Компилирует OpenMP-программу локально под разные N, прогоняет по THREADS_LIST
# и сохраняет замеры в experiment_name/results.csv

set -euo pipefail

# ================= НАСТРОЙКИ ЭКСПЕРИМЕНТА =================
EXP_NAME="${1:-exp_$(date +%Y%m%d_%H%M%S)}"
SRC_FILE="main.c"
CC="gcc"
CFLAGS="-O3 -fopenmp -lm -Wall"
LDFLAGS="-lm"

# Перебираемые параметры
N_LIST=(30 50 70 90 100 200)
THREADS_LIST=(1 2 4 8 10)
REPEATS=3

# Таймаут на один запуск в секундах (0 — без ограничения)
TIMEOUT_SEC=900
# ==========================================================

EXP_DIR="$PWD/$EXP_NAME"
BIN_DIR="$EXP_DIR/bins"
CSV_FILE="$EXP_DIR/results.csv"

mkdir -p "$EXP_DIR" "$BIN_DIR"

# 1. Компиляция бинарников под каждое N
echo "=== Компиляция ==="
for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}"
    echo "Компилирую N=$N -> $BIN"
    "$CC" $CFLAGS -DN="$N" "$SRC_FILE" -o "$BIN" $LDFLAGS
done

# 2. Локальный запуск и замер времени
echo "=== Запуск эксперимента: $EXP_NAME ==="
echo "run_id,N,threads,iteration,time_sec,exit_code" > "$CSV_FILE"

RUN_ID=0

for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}"
    for T in "${THREADS_LIST[@]}"; do
        for (( iter=1; iter<=REPEATS; iter++ )); do
            RUN_ID=$((RUN_ID + 1))
            RUN_DIR="$EXP_DIR/run_${RUN_ID}"
            mkdir -p "$RUN_DIR"

            echo -n "[Run #$RUN_ID] N=$N, threads=$T, iter=$iter/$REPEATS ... "

            t_start=$(date +%s.%N)

            # Отключаем set -e на время запуска, чтобы ошибка программы не прервала весь скрипт
            set +e
            if (( TIMEOUT_SEC > 0 )) && command -v timeout >/dev/null 2>&1; then
                OMP_NUM_THREADS="$T" timeout "$TIMEOUT_SEC" "$BIN" > "$RUN_DIR/prog.out" 2> "$RUN_DIR/prog.err"
            else
                OMP_NUM_THREADS="$T" "$BIN" > "$RUN_DIR/prog.out" 2> "$RUN_DIR/prog.err"
            fi
            rc=$?
            set -e

            t_end=$(date +%s.%N)

            # Утилита timeout возвращает код 124 при превышении лимита времени
            if (( rc == 124 )); then
                time_val="inf"
                rc_val="TIMEOUT"
            else
                time_val=$(awk -v s="$t_start" -v e="$t_end" 'BEGIN { printf "%.6f", e - s }')
                rc_val="$rc"
            fi

            echo "$time_val" > "$RUN_DIR/time.txt"
            echo "$rc_val" > "$RUN_DIR/exit_code.txt"
            echo "${RUN_ID},${N},${T},${iter},${time_val},${rc_val}" >> "$CSV_FILE"

            echo "done (${time_val}s, rc=${rc_val})"
        done
    done
done

echo "=== Готово! Результаты сохранены в $CSV_FILE ==="
