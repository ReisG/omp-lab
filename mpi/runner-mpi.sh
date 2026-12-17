#!/bin/bash
# ============================================================
# Прогон MPI-версии на суперкомпьютере Polus (LSF).
# Запускается на логин-узле Polus из корня репозитория:
#   ./mpi/runner-mpi.sh mpi_scaling_test                 # берёт mpi/main.c
#   ./mpi/runner-mpi.sh my_exp my-mpi/main.c             # свой файл программы
# (путь ко второму аргументу — относительно корня репозитория или абсолютный)
#
# По аналогии с runner.sh: компиляция под каждое N на логин-узле,
# постановка задач в очередь через bsub, замер внешнего wall-clock
# времени (time.txt) + внутреннее время из prog.out (строка
# "# MPI meta:", максимум по процессам), сбор results.csv
# (колонка procs — число MPI-процессов).
#
# Порядок прогонов: снаружи — число процессов ПО УБЫВАНИЮ (80→1),
# внутри — размер задачи ПО ВОЗРАСТАНИЮ (100→500): первыми идут
# самые быстрые прогоны, тяжёлые (P=1, N=500) — последними. После
# постановки в очередь работает монитор прогресса (бар раз в 30 сек
# и строка «✓» на каждый завершившийся прогон).
#
# Про очередь: одновременно запущенных задач от одного пользователя
# не более 4 — этим занимается сам планировщик LSF (лишние задачи ждут
# в PEND), поэтому скрипт постановку в очередь не ограничивает;
# ретраи оставлены на случай временных отказов bsub.
# Захват целого узла: bsub -x (эксклюзивный режим LSF — узел занят
# только нашей задачей); span[ptile=20] — до 20 ядер на узел.
#
# Настройка LSF/MPI — переменными окружения:
#   MPICC   компилятор (по умолчанию mpicc). На Polus mpicc/mpirun
#           появляются после `module load SpectrumMPI` — скрипт
#           загружает модуль сам (и при компиляции, и внутри LSF-задачи)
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
# Исходный файл программы: второй аргумент (путь от корня репозитория
# или абсолютный), по умолчанию — mpi/main.c
SRC_FILE="${2:-$SCRIPT_DIR/main.c}"
if [ ! -f "$SRC_FILE" ]; then
    echo "ОШИБКА: исходник '$SRC_FILE' не найден (запускай из корня репозитория" >&2
    echo "или укажи абсолютный путь вторым аргументом)." >&2
    exit 2
fi
echo "Исходник: $SRC_FILE"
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

# На Polus mpicc/mpirun появляются только после загрузки MPI-модуля
# (документация: `module load SpectrumMPI` — предпочтительно, либо
# `module load OpenMPI`). Скрипт пробует загрузить модуль сам:
# `module` — shell-функция, в неинтерактивном скрипте её может не
# быть, поэтому при необходимости подключаем инициализацию модулей.
if ! command -v "$CC" >/dev/null 2>&1; then
    if ! command -v module >/dev/null 2>&1; then
        for m in /etc/profile.d/modules.sh /usr/share/Modules/init/bash; do
            if [ -f "$m" ]; then
                # shellcheck disable=SC1090
                . "$m" 2>/dev/null && break
            fi
        done
    fi
    if command -v module >/dev/null 2>&1; then
        echo "Загружаю MPI-модуль (SpectrumMPI или OpenMPI)..."
        module load SpectrumMPI 2>/dev/null || module load OpenMPI 2>/dev/null || true
    fi
fi

if ! command -v "$CC" >/dev/null 2>&1; then
    echo "ОШИБКА: компилятор '$CC' не найден (пробовал module load SpectrumMPI/OpenMPI)." >&2
    echo "Загрузите модуль вручную:  module load SpectrumMPI" >&2
    echo "и/или укажите свой: MPICC=... ./runner-mpi.sh ..." >&2
    exit 2
fi

# Перебираемые параметры
# N=1000 добавляйте осознанно: при p=1 это >15 мин (нужна очередь
# normal и WTIME=01:00+); при p>=8 укладывается в 00:15.
N_LIST=(100 200 300 500)
# На Polus 20 физических ядер на узел и 4 вычислительных узла → максимум
# для чистого MPI (1 процесс на ядро, целые узлы) — p=80.
# Верхний диапазон задания p=100..160 на Polus означал бы 2+ процесса
# на ядро (SMT) — обсуждается с преподавателем; диапазон до 160 потоков
# уже закрыт частью OpenMP.
P_LIST=(1 2 3 4 5 6 7 8 10 20 40 60 80)
# Порядок экспериментов: снаружи — число процессов ПО УБЫВАНИЮ
# (80, 60, ..., 1), внутри — размер задачи ПО ВОЗРАСТАНИЮ (100, ..., 500).
# Первыми идут самые быстрые прогоны (много процессоров, малая задача),
# самыми последними — самые тяжёлые (один процесс, большая задача).
P_LIST_REV=()
for (( i = ${#P_LIST[@]} - 1; i >= 0; i-- )); do
    P_LIST_REV+=( "${P_LIST[i]}" )
done

REPEATS=3
WTIME="00:15"        # лимит времени на 1 запуск (ЧЧ:ММ)
POLL_INTERVAL=5      # пауза (сек) между попытками постановки при отказе bsub
QUEUE=""             # очередь (-q); пусто = default (short). Если short
                     # отвергнет -n 80 (4 узла), поставьте QUEUE=normal

# Ядер на узел Polus для span[ptile]: 20 физических ядер POWER8
# (по 8 SMT-потоков на ядро). Точная ёмкость узла в слотах LSF (20 или
# 160) для захвата узла важна не так — эксклюзивность даёт флаг -x.
SLOTS_PER_NODE=20

EXP_DIR="$PWD/$EXP_NAME"
BIN_DIR="$EXP_DIR/bins"
CSV_FILE="$EXP_DIR/results.csv"

mkdir -p "$EXP_DIR" "$BIN_DIR"
# заголовок CSV сразу: при отказе bsub строка может попасть в файл раньше
# фазы сбора
echo "run_id,N,procs,iteration,time_sec,exit_code" > "$CSV_FILE"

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

for P in "${P_LIST_REV[@]}"; do
    for N in "${N_LIST[@]}"; do
        BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
        if (( P > N )); then
            echo "Пропуск N=$N P=$P: процессов больше, чем плоскостей"
            continue
        fi
        for (( iter=1; iter<=REPEATS; iter++ )); do
            RUN_ID=$((RUN_ID + 1))
            RUN_DIR="$EXP_DIR/run_${RUN_ID}"
            mkdir -p "$RUN_DIR"

            NODES=$(( (P + SLOTS_PER_NODE - 1) / SLOTS_PER_NODE ))

            echo "[Run #$RUN_ID] N=$N, procs=$P (nodes~$NODES), iter=$iter/$REPEATS"

            # MPI_PROCS=$P попадёт в лог LSF — по нему collect_results.py
            # опознаёт MPI-прогон; meta.txt дублирует мету на случай,
            # если лог не сохранился.
            submitted=0
            QOPT=()
            [ -n "$QUEUE" ] && QOPT=(-q "$QUEUE")
            for attempt in 1 2 3 4 5; do
                # -x — эксклюзивный режим LSF: выделенные узлы занято только
                # нашей задачей, чужие задания на них не ставятся, пока она
                # не завершится (требование: захват целого узла, чтобы не
                # делить ресурсы и не искажать замеры). Изоляцию даёт флаг,
                # а не число слотов, поэтому -n = P (ровно процессы).
                bsub -n "$P" ${QOPT[@]+"${QOPT[@]}"} \
                     -x \
                     -R "span[ptile=$SLOTS_PER_NODE]" \
                     -W "$WTIME" \
                     -o "$RUN_DIR/lsf.out" \
                     -e "$RUN_DIR/lsf.err" \
                     ". /etc/profile.d/modules.sh 2>/dev/null; \
                      module load SpectrumMPI 2>/dev/null || module load OpenMPI 2>/dev/null; \
                      export MPI_PROCS=$P; \
                      t_start=\$(date +%s.%N); \
                      $MPIRUN $MPIRUN_FLAGS $P '$BIN' > '$RUN_DIR/prog.out' 2> '$RUN_DIR/prog.err'; \
                      rc=\$?; \
                      t_end=\$(date +%s.%N); \
                      awk -v s=\"\$t_start\" -v e=\"\$t_end\" 'BEGIN { printf \"%.6f\n\", e - s }' > '$RUN_DIR/time.txt'; \
                      echo \"\$rc\" > '$RUN_DIR/exit_code.txt'; \
                      printf 'N=%d\nprocs=%d\nnodes=%d\n' $N $P $NODES > '$RUN_DIR/meta.txt'" \
                     > "$RUN_DIR/submit.log" 2>&1
                if grep -q "is submitted" "$RUN_DIR/submit.log" 2>/dev/null; then
                    submitted=1
                    break
                fi
                # если bsub отклонил именно из-за -x (очередь не поддерживает
                # эксклюзив) — ретраить бессмысленно, сообщаем сразу
                if grep -qi "exclusive" "$RUN_DIR/submit.log" 2>/dev/null; then
                    echo "  ОШИБКА: очередь не принимает -x (эксклюзивный режим)." >&2
                    echo "  Запроси у админов Polus очередь с поддержкой exclusive" >&2
                    echo "  либо убери -x и запрашивай все ядра узла: -n \$((NODES*SLOTS_PER_NODE))." >&2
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

# 3. Мониторинг прогресса: все задачи уже в очереди, выполняются они
# планировщиком (не более 4 одновременно — его дело). Пока очередь не
# пуста, раз в PROGRESS_INTERVAL сек печатаем строку прогресса;
# о каждом завершившемся прогоне сразу сообщаем строкой «✓».
PROGRESS_INTERVAL=30
BAR_W=30
TOTAL=${#RUN_META[@]}
if (( TOTAL > 0 )); then
    declare -A SEEN_DONE=()
    echo ""
    echo "=== Прогон ${TOTAL} задач; обновление каждые ${PROGRESS_INTERVAL} сек ==="
    while true; do
        done_cnt=0
        pending=()
        last_done="—"
        last_mt=0
        for meta in "${RUN_META[@]}"; do
            IFS=',' read -r rid n p iter <<< "$meta"
            RUN_DIR="$EXP_DIR/run_${rid}"
            if [[ -f "$RUN_DIR/time.txt" || -f "$RUN_DIR/exit_code.txt" ]]; then
                done_cnt=$((done_cnt + 1))
                tv=$(cat "$RUN_DIR/time.txt" 2>/dev/null || echo "?")
                if [[ -z "${SEEN_DONE[$rid]:-}" ]]; then
                    SEEN_DONE[$rid]=1
                    echo "  ✓ run_${rid}: N=${n}, P=${p}, it=${iter} (${tv} c)  [${done_cnt}/${TOTAL}]"
                fi
                if [[ -f "$RUN_DIR/time.txt" ]]; then
                    mt=$(stat -c %Y "$RUN_DIR/time.txt" 2>/dev/null || echo 0)
                    if (( mt > last_mt )); then
                        last_mt=$mt
                        last_done="run_${rid}: N=${n}, P=${p} (${tv} c)"
                    fi
                fi
            else
                pending+=("N=${n}/P=${p}")
            fi
        done

        filled=$(( done_cnt * BAR_W / TOTAL ))
        bar=""
        for (( i = 0; i < BAR_W; i++ )); do
            if (( i < filled )); then bar+="#"; else bar+="."; fi
        done
        pct=$(( done_cnt * 100 / TOTAL ))
        active=$(bjobs -noheader 2>/dev/null | wc -l)
        printf "[%s] %d/%d (%d%%) | в очереди LSF: %s | последний: %s | след.: %s\n" \
            "$bar" "$done_cnt" "$TOTAL" "$pct" "$active" "$last_done" "${pending[*]:0:3}"

        if (( active == 0 )); then
            break
        fi
        sleep "$PROGRESS_INTERVAL"
    done
fi

echo ""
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