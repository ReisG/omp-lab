#!/bin/bash
# ============================================================
# Локальный прогон MPI-версии (без LSF, для отладки и локальных
# замеров). Формат results.csv и структуры каталогов совпадает
# с runner.sh / runner-local.sh, поэтому результаты можно
# визуализировать utils/plot_heatmap.py (колонка procs — число
# MPI-процессов).
#
# Usage: ./runner-mpi-local.sh [experiment_name]
#
# Переменные окружения:
#   MPICC / MPIFLAGS  — компилятор и доп. флаги (см. mpi/Makefile);
#   MPIRUN            — лаунчер (по умолчанию mpirun);
#   COEFF_TABLES      — 0 (верная версия) или 1 (таблицы коэффициентов).
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

EXP_NAME="${1:-mpi_local_$(date +%Y%m%d_%H%M%S)}"
# Исходный файл программы: второй аргумент (или путь от корня репозитория),
# по умолчанию — mpi/main.c
SRC_FILE="${2:-$SCRIPT_DIR/main.c}"
if [ ! -f "$SRC_FILE" ]; then
    echo "ОШИБКА: исходник '$SRC_FILE' не найден." >&2
    exit 2
fi
echo "Исходник: $SRC_FILE"
CFLAGS="-O3 -Wall"

# Определение MPI-тулчейна: mpicc -> системный gcc + libmpi из conda
# (как в check_correctness.sh; на WSL conda-mpicc может требовать
# x86_64-conda-linux-gnu-cc — тогда используется эта запасная ветка).
CC="${MPICC:-}"
MPI_CFLAGS="${MPI_CFLAGS:-}"
MPIRUN="${MPIRUN:-}"
if [ -z "$CC" ]; then
    if command -v mpicc >/dev/null 2>&1 &&
       echo 'int main(void){return 0;}' | mpicc -x c - -o /tmp/.mpi_probe_$$ 2>/dev/null; then
        CC="mpicc"; rm -f /tmp/.mpi_probe_$$
    elif [ -f "$HOME/miniconda3/lib/libmpi.so" ]; then
        CC="gcc"
        MPI_CFLAGS="-I$HOME/miniconda3/include -L$HOME/miniconda3/lib -lmpi -lm -Wl,-rpath,$HOME/miniconda3/lib"
        MPIRUN="${MPIRUN:-$HOME/miniconda3/bin/mpirun}"
    else
        echo "ОШИБКА: не найден MPI-тулчейн (mpicc или conda libmpi)." >&2
        exit 2
    fi
fi
[ -n "$MPIRUN" ] || MPIRUN="mpirun"
COEFF_TABLES="${COEFF_TABLES:-0}"
# 1 -> добавить -DCOEFF_TABLES; 0 -> макрос не определять вовсе
TABLES_FLAG=""
if [ "$COEFF_TABLES" = "1" ]; then
    TABLES_FLAG="-DCOEFF_TABLES"
fi

# Перебираемые параметры
N_LIST=(30 50 70 90 100 200)
P_LIST=(1 2 3 4 5 6 8 10 12)
# Порядок прогонов: снаружи — процессоры ПО УБЫВАНИЮ, внутри — размер
# задачи ПО ВОЗРАСТАНИЮ: быстрые прогоны (много ядер, малый N) первыми,
# тяжёлые (P=1, большой N) последними.
P_LIST_REV=()
for (( i = ${#P_LIST[@]} - 1; i >= 0; i-- )); do
    P_LIST_REV+=( "${P_LIST[i]}" )
done
REPEATS=2
TIMEOUT_SEC=900

# Куда складывать эксперимент (как в runner.sh — внутри experiments/)
EXP_DIR="$REPO_DIR/experiments/$EXP_NAME"
BIN_DIR="$EXP_DIR/bins"
CSV_FILE="$EXP_DIR/results.csv"

mkdir -p "$EXP_DIR" "$BIN_DIR"

# 1. Компиляция бинарников под каждое N
echo "=== Компиляция (COEFF_TABLES=$COEFF_TABLES) ==="
for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
    echo "Компилирую N=$N -> $BIN"
    # shellcheck disable=SC2086
    "$CC" $CFLAGS $TABLES_FLAG -DN="$N" "$SRC_FILE" -o "$BIN" $MPI_CFLAGS
done

# 2. Локальный запуск и замер времени
echo "=== Запуск эксперимента: $EXP_NAME ==="
echo "run_id,N,procs,iteration,time_sec,exit_code" > "$CSV_FILE"

RUN_ID=0
RUN_SEQ=0
# всего прогонов — для прогресса [k/TOTAL]
TOTAL_RUNS=0
for P in "${P_LIST_REV[@]}"; do
    for N in "${N_LIST[@]}"; do
        if (( P <= N )); then TOTAL_RUNS=$((TOTAL_RUNS + REPEATS)); fi
    done
done
for P in "${P_LIST_REV[@]}"; do
    for N in "${N_LIST[@]}"; do
        BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
        if (( P > N )); then
            echo "Пропуск N=$N P=$P: процессов больше, чем плоскостей"
            continue
        fi
        for (( iter=1; iter<=REPEATS; iter++ )); do
            RUN_ID=$((RUN_ID + 1))
            RUN_SEQ=$((RUN_SEQ + 1))
            RUN_DIR="$EXP_DIR/run_${RUN_ID}"
            mkdir -p "$RUN_DIR"

            echo -n "[Run $RUN_SEQ/$TOTAL_RUNS] N=$N, procs=$P, iter=$iter/$REPEATS ... "

            t_start=$(date +%s.%N)
            set +e
            if (( TIMEOUT_SEC > 0 )) && command -v timeout >/dev/null 2>&1; then
                timeout "$TIMEOUT_SEC" "$MPIRUN" -np "$P" "$BIN" \
                    > "$RUN_DIR/prog.out" 2> "$RUN_DIR/prog.err"
            else
                "$MPIRUN" -np "$P" "$BIN" \
                    > "$RUN_DIR/prog.out" 2> "$RUN_DIR/prog.err"
            fi
            rc=$?
            set -e
            t_end=$(date +%s.%N)

            if (( rc == 124 )); then
                time_val="inf"
                rc_val="TIMEOUT"
            else
                time_val=$(awk -v s="$t_start" -v e="$t_end" 'BEGIN { printf "%.6f", e - s }')
                rc_val="$rc"
            fi

            echo "$time_val" > "$RUN_DIR/time.txt"
            echo "$rc_val"   > "$RUN_DIR/exit_code.txt"
            printf 'N=%d\nprocs=%d\n' "$N" "$P" > "$RUN_DIR/meta.txt"
            echo "${RUN_ID},${N},${P},${iter},${time_val},${rc_val}" >> "$CSV_FILE"

            echo "done (${time_val}s, rc=${rc_val})"
        done
    done
done

echo "=== Готово! Прогонов: $RUN_SEQ/$TOTAL_RUNS; результаты: $CSV_FILE ==="
echo "Визуализация: python3 utils/plot_heatmap.py $CSV_FILE"