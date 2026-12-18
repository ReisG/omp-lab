#!/usr/bin/env bash
# =============================================================
# runner-mpi-cluster.sh — прогон MPI-эксперимента на кластере
# БЕЗ планировщика (прямой mpirun с manager-узла).
#
# Отличие от runner-mpi.sh (Polus/LSF):
#   - нет bsub/очереди: задачи идут СТРОГО ПОСЛЕДОВАТЕЛЬНО,
#     одна за раз (кластер маленький, арбитора нет — два
#     одновременных mpirun подерутся за слоты и исказят замеры);
#   - размещение процессов задаётся hostfile (--hostfile),
#     одинаковым синтаксисом для OpenMPI и MPICH;
#   - P <= SLOTS  -> прогон на одном узле (чистый shared-memory
#     замер без сети); P > SLOTS -> по всем узлам hostfile;
#   - бинарник компилируется на manager и, если home НЕ общий,
#     копируется на воркеры по тому же абсолютному пути.
#
# Формат результатов идентичен runner-mpi.sh: каталоги run_<id>/
# (prog.out, prog.err, time.txt, exit_code.txt, meta.txt) и
# results.csv с заголовком run_id,N,procs,iteration,time_sec,
# exit_code — collect_results.py и plot_heatmap.py работают
# без изменений.
#
# Использование:
#   ./mpi/runner-mpi-cluster.sh <имя_эксперимента> [файл_источника]
#   пример: ./mpi/runner-mpi-cluster.sh my_cluster_exp my-mpi/main.c
#
# Переменные окружения (все — с дефолтами, можно не задавать):
#   HOSTS     список узлов через пробел, manager включён.
#             По умолчанию: tower1 tower2 tower3 (3 x Dell Precision
#             3650, i7-11700 8c/16t, 31 GiB, 1 GbE). TODO: сверь имена
#             (tower2 — предположение!) или задай HOSTS=...
#   SLOTS     слотов на узел в hostfile (логических ядер; для
#             чистых кривых ставь физических, т.е. вдвое меньше).
#             Пишется только в hostfile OpenMPI; MPICH/Hydra слоты
#             игнорирует — там ограничением служит сам -np.
#   CC        компилятор (по умолчанию mpicc)
#   CFLAGS    флаги компиляции (по умолчанию "-O3 -Wall")
#   MPIRUN    лаунчер (по умолчанию mpirun)
#   MPIRUN_FLAGS доп. флаги mpirun (по умолчанию пусто)
#   MPIFLAGS  библиотеки для линковки, если mpicc не линкует сам
#             (по умолчанию "-lm": системный mpicc на Ubuntu не тянет libm,
#              а exp()/log() в коде есть; конда-mpich дополнительно:
#              -I... -L... -lmpi -Wl,-rpath,...)
#   N_LIST    размеры сетки (по умолчанию "100 200 300 500")
#   P_LIST    числа процессов (по умолчанию "1 2 4 6 8 12 16 24 32 48")
#   REPEATS   прогонов на конфигурацию (по умолчанию 2; кластер
#             свой и тихий — 2 хватает, для отчёта можно 3)
#   COEFF_TABLES  1 -> -DCOEFF_TABLES (таблицы sin/cos/exp)
#   TIMEOUT_SEC   таймаут на прогон (по умолчанию 1800 c: один зависший
#                 прогон не должен останавливать всю серию; 0 = без
#                 ограничения). Зависший прогон получит rc=124 и будет
#                 пропущен collect_results.py.
#   CHECK_SSH     1 = проверять ssh до узлов (0 только для теста)
#   SYNC_BIN      1 = копировать бинарник на воркеры (0 только если
#                 home общий или тест на одной машине)
#   FORCE_HOSTFILE auto|single|full — жёстко задать hostfile
# =============================================================
set -uo pipefail

# Двоичная точка всегда должна быть точкой: на узлах с LC_NUMERIC=ru_RU.UTF-8
# awk/printf "%.6f" печатает запятую, и поля results.csv разъезжаются (время
# распадается на два поля, exit_code превращается в дробную часть). LC_ALL=C
# заодно фиксирует %g-вывод программ внутри прогонов — для замеров это нужно.
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_DIR" || exit 1

EXP_NAME="${1:-}"
if [ -z "$EXP_NAME" ]; then
    echo "Использование: $0 <имя_эксперимента> [файл_источника]" >&2
    exit 2
fi
SRC_FILE="${2:-$SCRIPT_DIR/main.c}"
case "$SRC_FILE" in
    /*) ;;
    *) SRC_FILE="$PWD/$SRC_FILE" ;;
esac
if [ ! -f "$SRC_FILE" ]; then
    echo "ОШИБКА: файл источника не найден: $SRC_FILE" >&2
    exit 2
fi
echo "Исходник: $SRC_FILE"

# --- Узлы и слоты -------------------------------------------------
# Имена по умолчанию — tower1..tower3; сверь со своей таблицей адресов.
HOSTS="${HOSTS:-tower1 tower2 tower3}"
MANAGER="$(hostname -s)"
SLOTS="${SLOTS:-16}"
CHECK_SSH="${CHECK_SSH:-1}"
SYNC_BIN="${SYNC_BIN:-1}"
FORCE_HOSTFILE="${FORCE_HOSTFILE:-auto}"

# --- Компилятор / лаунчер -----------------------------------------
# CC или MPICC (как в остальных runner'ах репозитория)
if [ -n "${MPICC:-}" ]; then CC="$MPICC"; fi
CC="${CC:-mpicc}"
CFLAGS="${CFLAGS:--O3 -Wall}"
MPIRUN="${MPIRUN:-mpirun}"
MPIRUN_FLAGS="${MPIRUN_FLAGS:-}"
MPIFLAGS="${MPIFLAGS:--lm}"
COEFF_TABLES="${COEFF_TABLES:-0}"
TABLES_FLAG=""
if [ "$COEFF_TABLES" = "1" ]; then
    TABLES_FLAG="-DCOEFF_TABLES"
fi
TIMEOUT_SEC="${TIMEOUT_SEC:-1800}"

# --- libfabric (MPICH ch4:ofi): фиксация транспорта ------------------------
# На узлах с docker-интерфейсами (docker_gwbridge/veth; 172.18.0.0/16 одинаков
# на всех узлах) libfabric может выбрать не тот интерфейс: межuzловой
# Send/Isend падает с "Other MPI error" или виснет (проверено на tower1-3).
# Лечится явным провайдером tcp и интерфейсом дефолтного маршрута.
# Всё переопределяется извне: FI_PROVIDER, FI_TCP_IFACE, FI_SOCKET_IFACE, NET_IFACE.
NET_IFACE="${NET_IFACE:-$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | head -n1)}"
export FI_PROVIDER="${FI_PROVIDER:-tcp}"
if [ -n "$NET_IFACE" ]; then
    export FI_TCP_IFACE="${FI_TCP_IFACE:-$NET_IFACE}"
    export FI_SOCKET_IFACE="${FI_SOCKET_IFACE:-$NET_IFACE}"
fi

# --- Перебираемые параметры ---------------------------------------
# Порядок как в runner-mpi.sh: снаружи P по убыванию (лёгкие первыми),
# внутри N по возрастанию (тяжёлые последними).
read -ra N_LIST <<< "${N_LIST:-100 200 300 500}"
read -ra P_LIST <<< "${P_LIST:-1 2 4 6 8 12 16 24 32 48}"
REPEATS="${REPEATS:-2}"
P_LIST_REV=()
for (( i=${#P_LIST[@]}-1; i>=0; i-- )); do
    P_LIST_REV+=("${P_LIST[i]}")
done

if ! command -v "$CC" >/dev/null 2>&1; then
    echo "ОШИБКА: компилятор '$CC' не найден." >&2
    echo "На узлах кластера MPI не установлен: поставь его (sudo apt install mpich" >&2
    echo "на всех трёх машинах) или conda-mpich в home на всех трёх (одинаковый путь!)." >&2
    echo "Либо укажи свой: MPICC=... / CC=... $0 ..." >&2
    exit 2
fi
if ! command -v "$MPIRUN" >/dev/null 2>&1; then
    echo "ОШИБКА: лаунчер '$MPIRUN' не найден (тот же совет про установку MPI)." >&2
    exit 2
fi

EXP_DIR="$PWD/$EXP_NAME"
BIN_DIR="$EXP_DIR/bins"
CSV_FILE="$EXP_DIR/results.csv"
HOSTFILE_FULL="$EXP_DIR/hostfile_full"
HOSTFILE_SINGLE="$EXP_DIR/hostfile_single"

# Формат hostfile отличается у OpenMPI и MPICH: OpenMPI понимает
# "host slots=N", MPICH/Hydra — только "host" (слоты игнорирует).
# Для MPICH ограничением служит сам -np (кластер свой, мы его не
# делим). Определяем flavor по --version.
MPI_FLAVOR=openmpi
if "$MPIRUN" --version 2>&1 | head -2 | grep -qiE 'mpich|hydra'; then
    MPI_FLAVOR=mpich
fi
hostfile_line() {
    if [ "$MPI_FLAVOR" = openmpi ]; then
        echo "$1 slots=$SLOTS"
    else
        # Hydra по умолчанию раскладывает ранги round-robin по хостам
        # (rank0->host1, rank1->host2, ...): каждая соседняя пара рангов
        # оказывается на разных узлах и весь halo-обмен идёт по сети.
        # Форма "host:count" прибивает ранги к узлам подряд: первые $SLOTS
        # на первом хосте, следующие $SLOTS на втором и т.д.
        echo "$1:$SLOTS"
    fi
}

mkdir -p "$EXP_DIR" "$BIN_DIR"
# Существующий results.csv НЕ перезаписываем: новые серии дописываются к уже
# посчитанным точкам того же эксперимента; заголовок — только для нового файла.
if [ ! -f "$CSV_FILE" ]; then
    echo "run_id,N,procs,iteration,time_sec,exit_code" > "$CSV_FILE"
fi

# hostfile'ы: full — все узлы, single — только manager
: > "$HOSTFILE_FULL"
: > "$HOSTFILE_SINGLE"
for h in $HOSTS; do
    hostfile_line "$h" >> "$HOSTFILE_FULL"
done
hostfile_line "$MANAGER" > "$HOSTFILE_SINGLE"

# Всего слотов в кластере: защита от P выше железа (MPICH slots не
# ограничивает — ограничиваем сами).
NODE_COUNT=$(wc -w <<< "$HOSTS")
TOTAL_SLOTS=$(( SLOTS * NODE_COUNT ))

# --- 1. Компиляция бинарников под каждое N (на manager) ------------
echo "=== Компиляция (COEFF_TABLES=$COEFF_TABLES) ==="
for N in "${N_LIST[@]}"; do
    BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
    echo "Компилирую N=$N -> $BIN"
    # shellcheck disable=SC2086
    "$CC" $CFLAGS $TABLES_FLAG -DN="$N" "$SRC_FILE" -o "$BIN" $MPIFLAGS || {
        echo "ОШИБКА компиляции N=$N" >&2; exit 3;
    }
done

# --- 2. Доступность узлов и бинарников -----------------------------
if [ "$CHECK_SSH" = "1" ]; then
    echo "=== Проверка ssh до узлов ==="
    for h in $HOSTS; do
        if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$h" true 2>/dev/null; then
            echo "ОШИБКА: нет passwordless ssh до '$h'." >&2
            echo "Настрой ключи: ssh-keygen + ssh-copy-id на все узлы (включая manager)." >&2
            exit 2
        fi
        echo "  ok: $h"
        # rsync на воркере нужен для синхронизации бинарников
        if ! ssh -o BatchMode=yes "$h" 'command -v rsync' >/dev/null 2>&1; then
            echo "  ВНИМАНИЕ: на '$h' нет rsync — синхронизация бинарников упадёт;" >&2
            echo "           поставь там: sudo apt install rsync" >&2
        fi
        # Занятость узла: swap/RAM в использовании — кто-то уже работает.
        occ=$(ssh -o BatchMode=yes "$h" \
              "free -m | awk 'NR==2{m=\$3} NR==3{s=\$3} END{printf \"%s %s\", m, s}'" \
              2>/dev/null) || occ=""
        if [ -n "$occ" ]; then
            read -r mem_used swap_used <<< "$occ"
            if [ "${swap_used:-0}" -gt 0 ]; then
                echo "  ВНИМАНИЕ: на '$h' занят swap: ${swap_used} МБ (RAM: ${mem_used} МБ)"
                echo "           перед замерами проверь who/top — данные будут шумными"
            fi
        fi
    done
    # hello-world по полному hostfile: проверяет ssh, пути и firewall
    # (MPI по TCP через блокирующий firewall висит, а не отказывает).
    echo "=== hello-world mpirun по полному hostfile ==="
    hw_out=$("$MPIRUN" $MPIRUN_FLAGS --hostfile "$HOSTFILE_FULL" -np 2 hostname 2>&1)
    hw_rc=$?
    hw_lines=$(printf '%s\n' "$hw_out" | grep -c .)
    if [ "$hw_rc" != 0 ] || [ "$hw_lines" -lt 2 ]; then
        echo "ОШИБКА: hello-world mpirun не взлетел (rc=$hw_rc, строк=$hw_lines):" >&2
        printf '%s\n' "$hw_out" | head -5 >&2
        echo "Проверь: passwordless ssh между узлами, одинаковые пути к MPI-библиотекам," >&2
        echo "и firewall между узлами (MPI по TCP использует эфемерные порты)." >&2
        exit 2
    fi
    echo "  ok: $hw_lines/2 рангов"
fi

if [ "$SYNC_BIN" = "1" ]; then
    if ! command -v rsync >/dev/null 2>&1; then
        echo "ОШИБКА: на manager'е нет rsync — синхронизация бинарников невозможна." >&2
        echo "Поставь: sudo apt install rsync (и на воркерах тоже)." >&2
        exit 2
    fi
    echo "=== Синхронизация бинарников на узлы ==="
    # mpirun требует ОДИНАКОВЫЙ абсолютный путь к бинарнику на всех
    # узлах. Если home общий (NFS) — копировать нечего; если пути на
    # узлах разные — задай REMOTE_ROOT одинаковым на всех машинах.
    for N in "${N_LIST[@]}"; do
        BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
        for h in $HOSTS; do
            [ "$h" = "$MANAGER" ] && continue
            if ssh -o BatchMode=yes "$h" "test -f '$BIN'" 2>/dev/null; then
                continue
            fi
            if ! ssh -o BatchMode=yes "$h" "mkdir -p '$(dirname "$BIN")'" 2>/dev/null \
               || ! rsync -a "$BIN" "$h:$BIN" 2>/dev/null; then
                echo "ОШИБКА: не скопировал '$BIN' на '$h'." >&2
                echo "mpirun требует ОДИНАКОВЫЙ абсолютный путь на всех узлах." >&2
                echo "Если логины home на узлах разные — положи репозиторий под" >&2
                echo "одинаковым путём на всех машинах (например /tmp/omp-lab," >&2
                echo " writable всем) и запускай runner оттуда." >&2
                exit 2
            fi
            echo "  скопирован N=$N -> $h"
        done
    done
fi

# --- 3. Последовательный прогон ------------------------------------
# Прерывание: убиваем локальный mpirun и напоминаем почистить воркеры.
trap 'echo ""; echo "Прервано: убиваю локальный mpirun..."; \
      pkill -x mpirun 2>/dev/null || true; \
      echo "Проверь воркеры вручную: ssh <host> \"pkill -u $USER -f prog_N\""; \
      exit 130' INT TERM

TOTAL=$(( ${#P_LIST_REV[@]} * ${#N_LIST[@]} * REPEATS ))
DONE=0
# Нумерация run_* продолжается от последнего существующего каталога: новая
# серия дописывается к тому же эксперименту, не затирая старые прогоны.
RUN_ID=$(ls -d "$EXP_DIR"/run_* 2>/dev/null | sed 's/.*run_//' | sort -n | tail -1)
RUN_ID=${RUN_ID:-0}
echo "=== Запуск эксперимента: $EXP_NAME ($TOTAL прогонов, последовательно) ==="

for P in "${P_LIST_REV[@]}"; do
    for N in "${N_LIST[@]}"; do
        BIN="$BIN_DIR/prog_N${N}_opt${COEFF_TABLES}"
        if (( P > N )); then
            echo "Пропуск N=$N P=$P: процессов больше, чем плоскостей"
            continue
        fi
        if (( P > TOTAL_SLOTS )); then
            echo "Пропуск N=$N P=$P: P=$P выше слотов кластера ($TOTAL_SLOTS)"
            continue
        fi
        case "$FORCE_HOSTFILE" in
            single) HF="$HOSTFILE_SINGLE" ;;
            full)   HF="$HOSTFILE_FULL" ;;
            *) if (( P <= SLOTS )); then HF="$HOSTFILE_SINGLE"; else HF="$HOSTFILE_FULL"; fi ;;
        esac
        NODES=1
        [ "$HF" = "$HOSTFILE_FULL" ] && NODES=$(wc -l < "$HOSTFILE_FULL")
        for (( iter=1; iter<=REPEATS; iter++ )); do
            RUN_ID=$((RUN_ID + 1))
            RUN_DIR="$EXP_DIR/run_${RUN_ID}"
            mkdir -p "$RUN_DIR"
            DONE=$((DONE + 1))

            TO=""
            [ "$TIMEOUT_SEC" != "0" ] && TO="timeout $TIMEOUT_SEC"

            t_start=$(date +%s.%N)
            # shellcheck disable=SC2086
            $TO "$MPIRUN" $MPIRUN_FLAGS --hostfile "$HF" -np "$P" "$BIN" \
                > "$RUN_DIR/prog.out" 2> "$RUN_DIR/prog.err"
            rc=$?
            t_end=$(date +%s.%N)
            tv=$(awk -v s="$t_start" -v e="$t_end" 'BEGIN { printf "%.6f", e - s }')

            echo "$tv"  > "$RUN_DIR/time.txt"
            echo "$rc"  > "$RUN_DIR/exit_code.txt"
            printf 'N=%d\nprocs=%d\nnodes=%d\nhostfile=%s\nts=%s\nhost=%s\n' \
                "$N" "$P" "$NODES" "$(basename "$HF")" "$(date -Is)" "$MANAGER" \
                > "$RUN_DIR/meta.txt"
            echo "$RUN_ID,$N,$P,$iter,$tv,$rc" >> "$CSV_FILE"

            echo "[$DONE/$TOTAL] done P=$P N=$N t=${tv}s rc=$rc (run_${RUN_ID})"
        done
    done
done

echo "=== Готово: $RUN_ID прогонов ==="
echo "Данные: $CSV_FILE"
echo "Сводка: ~/miniconda3/bin/python3 utils/collect_results.py $EXP_NAME"
echo "График: ~/miniconda3/bin/python3 utils/plot_heatmap.py $EXP_NAME/results.csv"