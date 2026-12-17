#!/usr/bin/env bash
#
# Проверка корректности MPI-версии (п.3 задания).
#
# Что проверяется:
#   1. COEFF_TABLES=1 даёт побитово тот же результат, что COEFF_TABLES=0
#      (строка S= и вся трасса eps совпадают; отличается только время T=);
#   2. результат одинаков при любом числе процессов p (S= и трасса eps);
#   3. сравнение с последовательным baseline (метод Гаусса–Зейделя, коммит
#      02aaa37): при itmax=100 версии не сошлись и S различаются (ожидаемо,
#      это информационно); при itmax=3000 обе схемы сходятся к одной
#      фиксированной точке — относительная разница S мала (< 1e-6);
#   4. MPI-версия при p=1 совпадает с последовательным Якоби (влечётся из 2,3).
#
# Запуск:  ./check_correctness.sh [значения N]     (по умолчанию: 30 66)
# Нужны:  git (для baseline), gcc, MPI (mpicc/mpirun в PATH,
#         либо conda: ~/miniconda3 с libmpi — тогда используется gcc + libmpi).
set -uo pipefail

BASELINE_COMMIT=02aaa37          # коммит "baseline added" — исходная программа
N_LIST="${*:-30 66}"
CONV_ITMAX=3000

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

# ----------------------------------------------------------------------
# определение MPI-тулчейна: mpicc -> системный gcc + libmpi из conda
# ----------------------------------------------------------------------
CC_MPI=""; MPIRUN_BIN=""; EXTRA_FLAGS=""
if [ -n "${MPICC:-}" ] && command -v "$MPICC" >/dev/null 2>&1; then
    CC_MPI="$MPICC"; EXTRA_FLAGS="${MPIFLAGS:-}"
    MPIRUN_BIN="${MPIRUN:-mpirun}"
elif command -v mpicc >/dev/null 2>&1 &&
     echo 'int main(void){return 0;}' | mpicc -x c - -o "$BUILD/probe" 2>/dev/null; then
    CC_MPI="mpicc"; MPIRUN_BIN="${MPIRUN:-mpirun}"
elif [ -f "$HOME/miniconda3/lib/libmpi.so" ]; then
    CC_MPI="gcc"
    EXTRA_FLAGS="-I$HOME/miniconda3/include -L$HOME/miniconda3/lib -lmpi -lm -Wl,-rpath,$HOME/miniconda3/lib"
    MPIRUN_BIN="$HOME/miniconda3/bin/mpirun"
fi
if [ -z "$CC_MPI" ]; then
    echo "ОШИБКА: не найден MPI-тулчейн (mpicc или conda libmpi)." >&2
    exit 2
fi
echo "MPI toolchain: $CC_MPI $EXTRA_FLAGS | launcher: $MPIRUN_BIN"

PASS=0
FAIL=0
ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
info() { echo "  INFO: $1"; }

# rel_diff a b -> печать относительной разницы
reldiff() {
    awk -v a="$1" -v b="$2" 'BEGIN{
        d = (a > b ? a - b : b - a);
        m = (b < 0 ? -b : b);
        if (m == 0) m = 1;
        printf "%.3e", d / m
    }'
}
get_S()    { grep -m1 '^S=' "$1" | sed 's/S=//'; }
get_eps()  { grep '^it=' "$1" | tail -1 | sed 's/.*eps=//'; }
get_iters(){ grep -m1 'MPI meta' "$1" | sed 's/.*iters=\([0-9]*\).*/\1/'; }

git -C "$REPO" show "$BASELINE_COMMIT:main.c" > "$BUILD/baseline.c" 2>/dev/null || {
    echo "ОШИБКА: не удалось достать baseline из коммита $BASELINE_COMMIT" >&2; exit 2; }

for N in $N_LIST; do
    echo ""
    echo "===================== N=$N ====================="
    P_MAX=$(( N < 4 ? N : 4 ))

    # --- сборка (COEFF_TABLES: определён -> таблицы, не определён -> напрямую)
    gcc -O2 -DN=$N "$BUILD/baseline.c" -o "$BUILD/base_N$N" -lm || exit 2
    gcc -O2 -DITMAX=$CONV_ITMAX -DN=$N "$BUILD/baseline.c" -o "$BUILD/base_conv_N$N" -lm || exit 2
    $CC_MPI -O3 -Wall -DN=$N "$REPO/mpi/main.c" $EXTRA_FLAGS -o "$BUILD/faith_N$N" || exit 2
    $CC_MPI -O3 -Wall -DCOEFF_TABLES -DN=$N "$REPO/mpi/main.c" $EXTRA_FLAGS -o "$BUILD/tab_N$N" || exit 2
    $CC_MPI -O3 -Wall -DITMAX=$CONV_ITMAX -DN=$N "$REPO/mpi/main.c" $EXTRA_FLAGS -o "$BUILD/faith_conv_N$N" || exit 2
    $CC_MPI -O3 -Wall -DCOEFF_TABLES -DITMAX=$CONV_ITMAX -DN=$N "$REPO/mpi/main.c" $EXTRA_FLAGS -o "$BUILD/tab_conv_N$N" || exit 2

    # --- прогон ---
    "$BUILD/base_N$N" > "$BUILD/base_N$N.out" 2>&1
    for p in $(seq 1 "$P_MAX"); do
        "$MPIRUN_BIN" -np "$p" "$BUILD/faith_N$N" > "$BUILD/faith_N${N}_p$p.out" 2>&1 || {
            bad "mpi p=$p завершился с ошибкой"; continue; }
    done
    "$MPIRUN_BIN" -np 1 "$BUILD/tab_N$N" > "$BUILD/tab_N${N}_p1.out" 2>&1
    "$BUILD/base_conv_N$N" > "$BUILD/base_conv_N$N.out" 2>&1
    "$MPIRUN_BIN" -np 2 "$BUILD/faith_conv_N$N" > "$BUILD/faith_conv_N${N}.out" 2>&1
    "$MPIRUN_BIN" -np 2 "$BUILD/tab_conv_N$N" > "$BUILD/tab_conv_N${N}.out" 2>&1

    # --- проверка 1: табличная версия побитово равна верной ---
    grep -v 'MPI meta' "$BUILD/faith_N${N}_p1.out" > "$BUILD/f1.txt"
    grep -v 'MPI meta' "$BUILD/tab_N${N}_p1.out"   > "$BUILD/f2.txt"
    if diff -q "$BUILD/f1.txt" "$BUILD/f2.txt" >/dev/null; then
        ok "COEFF_TABLES=1 побитово равен COEFF_TABLES=0 (S и трасса eps)"
    else
        bad "COEFF_TABLES меняет результат:"; diff "$BUILD/f1.txt" "$BUILD/f2.txt" | head -4
    fi

    # --- проверка 2: одинаковость при любом p ---
    same_p=0
    for p in $(seq 2 "$P_MAX"); do
        grep -v 'MPI meta' "$BUILD/faith_N${N}_p$p.out" > "$BUILD/fp.txt"
        if diff -q "$BUILD/f1.txt" "$BUILD/fp.txt" >/dev/null; then
            same_p=$((same_p+1))
        else
            info "p=$p отличается от p=1:"; diff "$BUILD/f1.txt" "$BUILD/fp.txt" | head -4
        fi
    done
    if (( P_MAX <= 1 || same_p == P_MAX - 1 )); then
        ok "результат одинаков для p=1..$P_MAX (S и трасса eps)"
    else
        bad "результат зависит от числа процессов"
    fi

    # --- проверка 3a: сравнение с baseline при itmax=100 (информационно) ---
    S_base=$(get_S "$BUILD/base_N$N.out")
    S_mpi=$(get_S "$BUILD/faith_N${N}_p1.out")
    eps_base=$(get_eps "$BUILD/base_N$N.out")
    info "itmax=100: baseline S=$S_base (eps=$(echo "$eps_base" | cut -c1-8)...), mpi S=$S_mpi, rel_diff=$(reldiff "$S_mpi" "$S_base")"
    info "  (схемы не сошлись: у обеих eps >> maxeps=1e-8 — расхождение ожидаемо)"

    # --- проверка 3b: сходимость к одной фиксированной точке ---
    conv_ok=1
    for f in "$BUILD/base_conv_N$N.out" "$BUILD/faith_conv_N${N}.out" "$BUILD/tab_conv_N${N}.out"; do
        eps=$(get_eps "$f"); its=$(get_iters "$f" 2>/dev/null || echo "?")
        converged=$(awk -v e="$eps" 'BEGIN{print (e < 1e-8) ? 1 : 0}')
        if [ "$converged" != "1" ]; then
            info "$(basename "$f"): не сошлось за $CONV_ITMAX итераций (eps=$eps)"
            conv_ok=0
        fi
    done
    S_bc=$(get_S "$BUILD/base_conv_N$N.out")
    S_fc=$(get_S "$BUILD/faith_conv_N${N}.out")
    S_tc=$(get_S "$BUILD/tab_conv_N${N}.out")
    d1=$(reldiff "$S_fc" "$S_bc"); d2=$(reldiff "$S_tc" "$S_bc")
    small=$(awk -v a="$d1" -v b="$d2" 'BEGIN{print (a < 1e-6 && b < 1e-6) ? 1 : 0}')
    if [ "$conv_ok" = 1 ] && [ "$small" = 1 ]; then
        ok "при itmax=$CONV_ITMAX все схемы сошлись к одной точке: rel_diff(baseline,mpi)=$d1, rel_diff(baseline,mpi+tables)=$d2"
    else
        bad "расхождение в тесте сходимости: conv_ok=$conv_ok rel_diff=$d1/$d2"
    fi
done

echo ""
echo "=========================================="
echo "ИТОГ: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1