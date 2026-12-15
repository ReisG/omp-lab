# ===========================================================
# Implements urgent data collection. Collection after failure
# generates experiment/results.csv that contains data for visualization
# usage: python3 collect_results.py omp_scaling_test 
# ===========================================================

import re
import sys
from collections import defaultdict
from pathlib import Path


def main():
    exp_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("omp_scaling_test")
    if not exp_dir.is_dir():
        raise FileNotFoundError(f"Папка эксперимента не найдена: {exp_dir}")

    run_dirs = []
    for d in exp_dir.iterdir():
        if d.is_dir():
            m = re.fullmatch(r"run_(\d+)", d.name)
            if m:
                run_dirs.append((int(m.group(1)), d))

    run_dirs.sort(key=lambda x: x[0])

    rows = []
    skipped = 0
    iter_counts = defaultdict(int)

    for run_id, rdir in run_dirs:
        time_file = rdir / "time.txt"
        rc_file = rdir / "exit_code.txt"
        lsf_file = rdir / "lsf.out"
        meta_file = rdir / "meta.txt"

        if not lsf_file.exists() and not meta_file.exists():
            skipped += 1
            continue

        lsf_text = lsf_file.read_text(errors="replace") if lsf_file.exists() else ""
        # Прогон OpenMP: OMP_NUM_THREADS=<T> в логе LSF;
        # прогон MPI: MPI_PROCS=<P> (ставит runner-mpi.sh) или meta.txt в каталоге запуска.
        m_omp = re.search(r"OMP_NUM_THREADS=(\d+)", lsf_text)
        m_mpi = re.search(r"MPI_PROCS=(\d+)", lsf_text)
        m_n = re.search(r"prog_N(\d+)", lsf_text)

        meta_n = None
        meta_t = None
        meta_is_mpi = False
        if meta_file.exists():
            meta_text = meta_file.read_text(errors="replace")
            mn = re.search(r"^N=(\d+)", meta_text, re.M)
            mt = re.search(r"^threads=(\d+)", meta_text, re.M)
            mp = re.search(r"^procs=(\d+)", meta_text, re.M)
            if mn:
                meta_n = int(mn.group(1))
            if mt:
                meta_t = int(mt.group(1))
            if mp:
                meta_t = int(mp.group(1))
                meta_is_mpi = True

        if m_n:
            n_val = int(m_n.group(1))
        elif meta_n is not None:
            n_val = meta_n
        else:
            skipped += 1
            continue

        is_mpi = False
        if m_omp:
            t_val = int(m_omp.group(1))
        elif m_mpi:
            t_val = int(m_mpi.group(1))
            is_mpi = True
        elif meta_t is not None:
            t_val = meta_t
            is_mpi = meta_is_mpi
        else:
            skipped += 1
            continue

        # Случай 1: задачу убил сам LSF по превышению лимита -W
        if not (time_file.exists() and rc_file.exists()):
            if "TERM_RUNLIMIT" in lsf_text:
                iter_counts[(n_val, t_val)] += 1
                rows.append((run_id, n_val, t_val, iter_counts[(n_val, t_val)], "inf", "TIMEOUT", is_mpi))
            else:
                skipped += 1
            continue

        time_val = time_file.read_text().strip()
        rc_val = rc_file.read_text().strip()

        # Случай 2: сработала утилита timeout (код 124 или 137)
        if rc_val in ("124", "137"):
            time_val = "inf"
            rc_val = "TIMEOUT"

        iter_counts[(n_val, t_val)] += 1
        rows.append((run_id, n_val, t_val, iter_counts[(n_val, t_val)], time_val, rc_val, is_mpi))

    csv_path = exp_dir / "results.csv"
    # Имя второй колонки: procs — для чистого MPI-эксперимента, иначе threads
    xcol = "procs" if rows and all(r[6] for r in rows) else "threads"
    with csv_path.open("w", encoding="utf-8") as f:
        f.write(f"run_id,N,{xcol},iteration,time_sec,exit_code\n")
        for row in rows:
            f.write(",".join(map(str, row[:6])) + "\n")

    print(f"Собрано записей: {len(rows)}, пропущено: {skipped}")
    print(f"Сохранено в: {csv_path}")


if __name__ == "__main__":
    main()