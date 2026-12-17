#!/bin/bash
# ============================================================
# Прогон MPI-версии на суперкомпьютере Polus (LSF).
# Запускается на логин-узле Polus из корня репозитория:
#   ./mpi/runner-mpi.sh mpi_scaling_test
#
# По аналогии с runner.sh: компиляция под каждое N на логин-узле,
# постановка задач в очередь через bsub, замер внешнего wall-clock
# времени (time.txt) + внутреннее время из prog.out (строка
# "# MPI meta:", максимум по процессам), сбор results.csv
# (колонка procs — число MPI-процессов).
#
# Ограничения очередей short/normal (hpc.cmc.msu.ru):
#   - не более 4 задач одновременно от одного пользователя;
#   - суммарно не более 200 ядер в очереди.
# Скрипт сам ограничивает число одновременно стоящих задач и
# ретраит постановку, если bsub её отклонил.
#
# Настройка LSF/MPI — переменными окружения:
#   MPICC   компилятор (по умолчанию mpicc; на Polus может
#           потребоваться module load ... перед запуском)
#   MPIRUN  лаунчер (по умолчанию mpirun; на Polus доступны
#           Spectrum MPI и Open MPI)
#   MPIRUN_FLAGS доп. флаги лаунчера (по умолчанию "-np")
#
# Альтернатива mpirun под LSF — рекомендованный на Polus скрипт
# mpisubmit.pl (http://hpc.cmc.msu.ru/node/243):
#   mpisubmit.pl -p <P> -w 00:15 <bin>
# Время в этом случае берётся из внутренней метрики программы
# (строка "# MPI meta: ... T=..."), она и есть время самого
# медленного процесса по условию задания.
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
cd "$REPO_DIR"

EXP_NAME="${1:-mpi_$(date +%Y%m%d_%H%M%S)}"
SRC_FILE="$SCRIPT_DIR/main.c"
CC="${MPICC:-mpicc}"
CFLAGS="-O3 -Wall"
MPIRUN="${MPIRUN:-mpirun}"
MPIRUN_FLAGS="${MPIRUN_FLAGS:--np}"
COEFF_TABLES="${COEFF_TABLES:-0}"
# 1 -> добавить -DCOEFF_TABLES; 0 -> макрос не определять вовсе
TABLES_FLAG=""
if [ "$COEFF_TABLES" = "1" ]; then
    TABLES_FLAG="-DCOEFF_TABLES"
fi

if ! command -v "$CC" >/dev/null 2>&1; then
    echo "ОШИБКА: компилятор '$CC' не найден. На Polus загрузите модуль MPI" >&2
    echo "(например: module load spectrum-mpi или module load gnu openmpi)" >&2
    echo "и/или укажите свой: MPICC=... ./runner-mpi.sh ..." >&2
    exit 2
fi

# Перебираемые параметры
# N=1000 добавляйте осознанно: при p=1 это >15 мин (нужна очередь
# normal и WTIME=01:00+); при p>=8 укладывается в 00:15.
N_LIST=(100 200 300 500)
# На Polus 20 физических ядер на узел; p>20 — расселение по узлам
# через span[ptile=20]. Список до 160 (п.6 задания) добавляйте
# при желании: 100 120 140 160 (160 = все потоки 4 узлов c SMT).
P_LIST=(1 2 3 4 5 6 7 8 10 20 40 60 80)

REPEATS=3
WTIME="00:15"        # лимит времени на 1 запуск (ЧЧ:ММ)
MAX_ACTIVE_JOBS=4    # лимит Polus: не более 4 задач одновременно
TOTAL_CORE_LIMIT=200 # лимит Polus: суммарно <= 200 ядер в очереди
POLL_INTERVAL=5      # пауза (сек) между проверками очереди
SPAN="span[ptile=20]"

EXP_DIR="$PWD/$EXP_NAME"
BIN_DIR="$EXP_DIR/bins"
CSV_FILE="$EXP_DIR/results.csv"

mkdir -p "$EXP_DIR" "$BIN_DIR"
# заголовок CSV сразу: при отказе bsub строка может попасть в файл раньше
# фазы сбора
echo "run_id,N,procs,iteration,time_sec,exit_code" > "$CSV_FILE"

# Ждём, пока число наших задач в LSF станет меньше лимита.
# Для больших P дополнительно режем лимит по правилу 200 ядер.
wait_for_slot() {
    local p=$1
    local limit=$(( TOTAL_CORE_LIMIT / p ))
    (( limit > MAX_ACTIVE_JOBS )) && limit=$MAX_ACTIVE_JOBS
    (( limit < 1 )) && limit=1
    while true; do
        local active
        active=$(bjobs -noheader 2>/dev/null | wc -l)
        if (( active < limit )); then
            break
        fi
        sleep "$POLL_INTERVAL"
    done
}

wait_all_jobs() {
    echo "Ожидание завершения всех задач в очереди..."
    while true; do
        local active
        active=$(bjobs -noheader 2>/dev/null | wc -l)
        if (( active == 0 )); then
            break
        fi
        sleep "$POLL_INTERVAL"
    done
}

# 1. Компиляция бинарников под каждое N (на логин-узле)
echo "=== Компиляция (COEFF_TABLES=$COEFF_TABLES) ==="
for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
    echo "Компилирую N=$N -> $BIN"
    # shellcheck disable=SC2086
    "$CC" $CFLAGS $TABLES_FLAG -DN="$N" "$SRC_FILE" -o "$BIN"
done

# 2. Постановка задач в очередь
echo "=== Запуск эксперимента: $EXP_NAME ==="
RUN_ID=0
declare -a RUN_META=()

for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
    for P in "${P_LIST[@]}"; do
        if (( P > N )); then
            echo "Пропуск N=$N P=$P: процессов больше, чем плоскостей"
            continue
        fi
        for (( iter=1; iter<=REPEATS; iter++ )); do
            RUN_ID=$((RUN_ID + 1))
            RUN_DIR="$EXP_DIR/run_${RUN_ID}"
            mkdir -p "$RUN_DIR"

            wait_for_slot "$P"

            echo "[Run #$RUN_ID] N=$N, procs=$P, iter=$iter/$REPEATS"

            # MPI_PROCS=$P попадёт в лог LSF — по нему collect_results.py
            # опознаёт MPI-прогон; meta.txt дублирует мету на случай,
            # если лог не сохранился.
            submitted=0
            for attempt in 1 2 3 4 5; do
                bsub -n "$P" \
                     -R "$SPAN" \
                     -W "$WTIME" \
                     -o "$RUN_DIR/lsf.out" \
                     -e "$RUN_DIR/lsf.err" \
                     "export MPI_PROCS=$P; \
                      t_start=\$(date +%s.%N); \
                      $MPIRUN $MPIRUN_FLAGS $P '$BIN' > '$RUN_DIR/prog.out' 2> '$RUN_DIR/prog.err'; \
                      rc=\$?; \
                      t_end=\$(date +%s.%N); \
                      awk -v s=\"\$t_start\" -v e=\"\$t_end\" 'BEGIN { printf \"%.6f\n\", e - s }' > '$RUN_DIR/time.txt'; \
                      echo \"\$rc\" > '$RUN_DIR/exit_code.txt'; \
                      printf 'N=%d\nprocs=%d\n' $N $P > '$RUN_DIR/meta.txt'" \
                     > "$RUN_DIR/submit.log" 2>&1
                if grep -q "is submitted" "$RUN_DIR/submit.log" 2>/dev/null; then
                    submitted=1
                    break
                fi
                echo "  bsub отклонил задачу (попытка $attempt), жду и повторяю..."
                sleep $(( POLL_INTERVAL * attempt * 2 ))
            done
            if (( submitted == 0 )); then
                echo "  ОШИБКА: не удалось поставить задачу в очередь" >&2
                echo "${RUN_ID},${N},${P},${iter},NA,SUBMIT_FAIL" >> "$CSV_FILE"
                continue
            fi

            RUN_META+=("${RUN_ID},${N},${P},${iter}")
        done
    done
done

# 3. Ожидание завершения и сбор результатов в CSV
wait_all_jobs

echo "=== Сбор результатов в $CSV_FILE ==="

# bash 4.2 (RHEL 7 на Polus) под set -u ругается на пустой массив
if ((${#RUN_META[@]} > 0)); then
for meta in "${RUN_META[@]}"; do
    IFS=',' read -r rid n p iter <<< "$meta"
    RUN_DIR="$EXP_DIR/run_${rid}"

    if [[ -f "$RUN_DIR/time.txt" && -f "$RUN_DIR/exit_code.txt" ]]; then
        time_val=$(cat "$RUN_DIR/time.txt")
        rc_val=$(cat "$RUN_DIR/exit_code.txt")
    elif grep -q "TERM_RUNLIMIT" "$RUN_DIR/lsf.out" 2>/dev/null; then
        time_val="inf"
        rc_val="TIMEOUT"
    else
        time_val="NA"
        rc_val="ERR"
    fi

    echo "${rid},${n},${p},${iter},${time_val},${rc_val}" >> "$CSV_FILE"
done
fi

echo "=== Готово! Результаты: $CSV_FILE ==="
echo "Визуализация: python3 utils/plot_heatmap.py $CSV_FILE"