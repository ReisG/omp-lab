/*
 * MPI-версия программы релаксации (часть 2 лабораторной работы).
 *
 * Алгоритм: итерационная релаксация трёхмерной матрицы по 6-точечному
 * шаблону. Ячейки, где !Active(i,j,k), никогда не изменяются (фактически
 * условия Дирихле); итерации идут до eps < maxeps или до itmax.
 *
 * Схема распараллеливания: одномерная декомпозиция по оси k (слои плоскостей).
 * Процесс r владеет плоскостями k в [k0, k1) и держит по одной фиктивной
 * (ghost) плоскости с каждой стороны — в них на каждом шаге принимаются
 * граничные плоскости соседей (MPI_Isend/MPI_Irecv + MPI_Waitall).
 *
 * Метод итерации: ЯКОБИ — новое поле целиком считается из старого
 * (два буфера cur/nxt с чередованием). В последовательной версии обновление
 * выполняется на месте (метод Гаусса–Зейделя); здесь выбран Якоби, потому что:
 *   - результат побитово одинаков при любом числе процессов (меняется лишь
 *     порядок суммирования в редукции S), трасса eps тоже совпадает;
 *   - это стандартная схема для MPI-шаблонов: обмен гало + редукция eps;
 *   - обе схемы сходятся к одной фиксированной точке — что проверяется
 *     скриптом check_correctness.sh при увеличенном itmax.
 *
 * Балансировка нагрузки: обновляются только ячейки с Active(i,j,k) == 1,
 * что возможно лишь на плоскостях k в (N/5, 4N/5) — «активная полоса»;
 * причём число активных ячеек одинаково на всех плоскостях этой полосы
 * (условие r2 зависит только от x,y). Поэтому процессы получают интервалы
 * плоскостей с весами: активная плоскость весит WEIGHT_ACTIVE, неактивная — 1.
 * Неактивные «окантовки» [0, N/5] и [4N/5, N-1] достаются крайним процессам
 * и в релаксации почти не стоят (целые плоскости пропускаются).
 *
 * Раскладка в памяти: логическая ячейка (i,j,k) лежит в буфере как
 * plane(k - k0 + 1)[j][i]; самое быстрое измерение i — непрерывно
 * (как в simple-optimize версии OpenMP).
 *
 * COEFF_TABLES: коэффициенты cx(i), cy(j), cz(k), sin(z) и компоненты
 * инициализации не зависят от итераций и могут быть вычислены один раз
 * в таблицы. При COEFF_TABLES=1 результат остаётся ПОБИТОВО ТЕМ ЖЕ
 * (те же double-значения, тот же порядок операций в формулах), но из
 * внутреннего цикла исчезают 2-4 транцендентные функции на ячейку.
 * По умолчанию 0 — «верная» параллелизация исходной программы;
 * 1 — оптимизированный вариант для сравнения (п.5б задания).
 *
 * Сборка:   mpicc -O3 -DN=<N> [-DCOEFF_TABLES=1] main.c -o prog -lm
 * Запуск:   mpirun -np <P> ./prog     (требуется P <= N)
 * Вывод:    трасса it/eps и строка S= в том же формате, что и у
 *           последовательной версии, плюс строка "# MPI meta:" с внутренним
 *           временем (максимум по процессам, как требует задание).
 */

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mpi.h>

#define Max(a,b) ((a)>(b)?(a):(b))
#ifndef N
#define N (2*2*2*2*2*2+2)
#endif
#ifndef ITMAX
#define ITMAX 100
#endif
#ifndef WEIGHT_ACTIVE
#define WEIGHT_ACTIVE 1000   /* вес активной плоскости при распределении k */
#endif
#ifndef COEFF_TABLES
#define COEFF_TABLES 0       /* 1 — таблицы коэффициентов (побитово тот же результат) */
#endif

#define NN ((size_t)N * (size_t)N)
#define PLANE(b, lk) ((b) + (size_t)(lk) * NN)

static inline int Active(int i, int j, int k) {
    double x = (double)i / (N - 1);
    double y = (double)j / (N - 1);
    double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
    return i > 0 && j > 0 && k > 0 &&
        i < N - 1 && j < N - 1 && k < N - 1 &&
        r2 > 0.035 && r2 < 0.22 &&
        k > N / 5 && k < 4 * N / 5;
}

/*
 * Обмен гало-плоскостями. buf — буфер, у которого плоскость 1 это k0,
 * плоскость nk это k1-1, плоскости 0 и nk+1 — фиктивные.
 * Отдаём соседу его границу: своя нижняя плоскость (lk=1) — тому, кто слева,
 * своя верхняя (lk=nk) — тому, кто справа; принимая соответствующим образом
 * в свои фиктивные плоскости. Один тег годится: сообщения различаются
 * по паре (source, tag), а на каждого соседа отправляется ровно одно сообщение.
 */
static void halo_exchange(double *buf, int nk, int rank, int size)
{
    MPI_Request req[4];
    int nreq = 0;
    int cnt = (int)NN;
    if (size <= 1 || nk <= 0) return;
    if (rank > 0) {
        MPI_Isend(PLANE(buf, 1),  cnt, MPI_DOUBLE, rank - 1, 100, MPI_COMM_WORLD, &req[nreq++]);
        MPI_Irecv(PLANE(buf, 0),  cnt, MPI_DOUBLE, rank - 1, 100, MPI_COMM_WORLD, &req[nreq++]);
    }
    if (rank < size - 1) {
        MPI_Isend(PLANE(buf, nk), cnt, MPI_DOUBLE, rank + 1, 100, MPI_COMM_WORLD, &req[nreq++]);
        MPI_Irecv(PLANE(buf, nk + 1), cnt, MPI_DOUBLE, rank + 1, 100, MPI_COMM_WORLD, &req[nreq++]);
    }
    MPI_Waitall(nreq, req, MPI_STATUSES_IGNORE);
}

/*
 * Границы интервалов плоскостей cut[0..size]: процесс r владеет [cut[r], cut[r+1]).
 * Взвешенное распределение: активные плоскости (N/5 < k < 4N/5) весят
 * WEIGHT_ACTIVE, остальные — 1. Затем выравниваются так, чтобы каждый процесс
 * получил хотя бы одну плоскость (возможно, пустую по активной части).
 */
static void compute_cuts(int *cut, int size)
{
    long long total = 0;
    for (int k = 0; k < N; k++)
        total += (k > N / 5 && k < 4 * N / 5) ? WEIGHT_ACTIVE : 1;

    cut[0] = 0;
    cut[size] = N;
    long long cum = 0;
    int r = 1;
    for (int k = 0; k < N && r < size; k++) {
        cum += (k > N / 5 && k < 4 * N / 5) ? WEIGHT_ACTIVE : 1;
        while (r < size && cum >= total * (long long)r / size) {
            cut[r] = k + 1;
            r++;
        }
    }
    while (r < size) cut[r++] = N;   /* страховка, на практике не срабатывает */

    /* строго возрастание: минимум одна плоскость на процесс */
    for (int i = 1; i < size; i++)
        if (cut[i] <= cut[i - 1]) cut[i] = cut[i - 1] + 1;
    for (int i = size - 1; i >= 1; i--)
        if (cut[i] >= cut[i + 1]) cut[i] = cut[i + 1] - 1;
}

int main(int argc, char **argv)
{
    MPI_Init(&argc, &argv);
    int rank, size;
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);

    if (size > N) {
        if (rank == 0)
            fprintf(stderr,
                "MPI: число процессов (%d) не может превышать N (%d): "
                "каждая плоскость k должна принадлежать хотя бы одному процессу\n",
                size, N);
        MPI_Finalize();
        return 1;
    }

    int *cut = (int *)malloc((size_t)(size + 1) * sizeof(int));
    if (!cut) { MPI_Abort(MPI_COMM_WORLD, 2); return 1; }
    compute_cuts(cut, size);
    int k0 = cut[rank], k1 = cut[rank + 1], nk = k1 - k0;

    size_t nplanes = (size_t)nk + 2;
    double *cur = (double *)malloc(nplanes * NN * sizeof(double));
    double *nxt = (double *)malloc(nplanes * NN * sizeof(double));
    if (!cur || !nxt) {
        fprintf(stderr, "MPI: не хватило памяти на ранге %d\n", rank);
        MPI_Abort(MPI_COMM_WORLD, 2);
    }
    memset(cur, 0, nplanes * NN * sizeof(double));
    memset(nxt, 0, nplanes * NN * sizeof(double));

#if COEFF_TABLES
    /* Таблицы коэффициентов: значения те же самые, что и в «верной» версии,
     * поэтому результат вычислений побитово не меняется. */
    double *tcx  = (double *)malloc((size_t)N * sizeof(double));  /* 1.0+0.1*cos(x) */
    double *tcy  = (double *)malloc((size_t)N * sizeof(double));  /* 0.8+0.1*sin(y) */
    double *tcz  = (double *)malloc((size_t)N * sizeof(double));  /* 0.6+0.1*exp(-z) */
    double *tsz  = (double *)malloc((size_t)N * sizeof(double));  /* sin(z)          */
    double *tcosz = (double *)malloc((size_t)N * sizeof(double)); /* cos(z), init    */
    double *tsin3z = (double *)malloc((size_t)N * sizeof(double));/* sin(3z), init   */
    double *tcosx = (double *)malloc((size_t)N * sizeof(double)); /* cos(x), init    */
    double *teR2 = (double *)malloc(NN * sizeof(double));         /* exp(-r2), init  */
    if (!tcx || !tcy || !tcz || !tsz || !tcosz || !tsin3z || !tcosx || !teR2) {
        fprintf(stderr, "MPI: не хватило памяти под таблицы на ранге %d\n", rank);
        MPI_Abort(MPI_COMM_WORLD, 2);
    }
    for (int t = 0; t < N; t++) {
        double v = (double)t / (N - 1);
        tcx[t]   = 1.0 + 0.1 * cos(v);
        tcy[t]   = 0.8 + 0.1 * sin(v);
        tcz[t]   = 0.6 + 0.1 * exp(-v);
        tsz[t]   = sin(v);
        tcosz[t] = cos(v);
        tsin3z[t] = sin(3.0 * v);
        tcosx[t] = cos(v);
    }
    for (int j = 0; j < N; j++) {
        double y = (double)j / (N - 1);
        for (int i = 0; i < N; i++) {
            double x = (double)i / (N - 1);
            double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
            teR2[(size_t)j * N + i] = exp(-r2);
        }
    }
#endif

    double t_start = MPI_Wtime();

    /* ---- init: каждый процесс заполняет свои плоскости.
     * Значение активной ячейки зависит от A[i-1][j][k] — цепочка идёт по i
     * внутри той же плоскости, то есть полностью локально. Обмен не нужен. */
    for (int k = k0; k < k1; k++) {
        int lk = k - k0 + 1;
        double *pl = PLANE(cur, lk);
#if COEFF_TABLES
        double cosz = tcosz[k], sin3z = tsin3z[k];
#else
        double z = (double)k / (N - 1);
        double cosz = cos(z), sin3z = sin(3.0 * z);
#endif
        for (int j = 0; j < N; j++) {
            double *row = pl + (size_t)j * N;
#if !COEFF_TABLES
            double y = (double)j / (N - 1);
#endif
            for (int i = 0; i < N; i++) {
                if (!Active(i, j, k)) {
#if COEFF_TABLES
                    double er2 = teR2[(size_t)j * N + i];
#else
                    double x = (double)i / (N - 1);
                    double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
                    double er2 = exp(-r2);
#endif
                    row[i] = 0.1 + 0.25 * er2 * cosz;
                } else {
#if COEFF_TABLES
                    row[i] = 0.7 * (2.0 + sin3z + tcosx[i]) + 0.3 * row[i - 1];
#else
                    double x = (double)i / (N - 1);
                    row[i] = 0.7 * (2.0 + sin3z + cos(x)) + 0.3 * row[i - 1];
#endif
                }
            }
        }
    }
    /* копия во второй буфер: неактивные ячейки в обоих буферах хранят
     * свои неизменные значения и в релаксации не перезаписываются */
    for (int lk = 1; lk <= nk; lk++)
        memcpy(PLANE(nxt, lk), PLANE(cur, lk), NN * sizeof(double));

    /* начальный обмен гало: фиктивные плоскости cur получают значения
     * граничных плоскостей соседей */
    halo_exchange(cur, nk, rank, size);

    const double maxeps = 1e-8;
    int itmax = ITMAX;
    int iters = 0;

    for (int it = 1; it <= itmax; it++) {
        double loc_eps = 0.;

        for (int lk = 1; lk <= nk; lk++) {
            int k = k0 + lk - 1;
            /* на плоскостях вне активной полосы активных ячеек нет */
            if (k <= N / 5 || k >= 4 * N / 5) continue;

#if COEFF_TABLES
            double cz = tcz[k], sz = tsz[k];
#else
            double z = (double)k / (N - 1);
            double cz = 0.6 + 0.1 * exp(-z);
            double sz = sin(z);
#endif
            const double *Pm = PLANE(cur, lk - 1);   /* плоскость k-1 */
            const double *P0 = PLANE(cur, lk);       /* плоскость k   */
            const double *Pp = PLANE(cur, lk + 1);   /* плоскость k+1 */
            double *Out = PLANE(nxt, lk);

            for (int j = 1; j < N - 1; j++) {
                double y = (double)j / (N - 1);
#if COEFF_TABLES
                double cy = tcy[j];
#else
                double cy = 0.8 + 0.1 * sin(y);
#endif
                const double *rjm = P0 + (size_t)(j - 1) * N;
                const double *r0  = P0 + (size_t)j * N;
                const double *rjp = P0 + (size_t)(j + 1) * N;
                const double *rmm = Pm + (size_t)j * N;
                const double *rmp = Pp + (size_t)j * N;
                double *ro = Out + (size_t)j * N;

                for (int i = 1; i < N - 1; i++) {
                    if (!Active(i, j, k)) continue;

                    double x = (double)i / (N - 1);
#if COEFF_TABLES
                    double cx = tcx[i];
#else
                    double cx = 1.0 + 0.1 * cos(x);
#endif
                    double old = r0[i];
                    double b = (cx * (r0[i - 1] + r0[i + 1])
                            + cy * (rjm[i] + rjp[i])
                            + cz * (rmm[i] + rmp[i])
                            + 0.4 * sz * cos(x + y))
                            / (2.0 * (cx + cy + cz) + 0.4);
                    double nv = old + 0.79 * (b - old);
                    ro[i] = nv;
                    double d = fabs(nv - old);
                    if (d > loc_eps) loc_eps = d;
                }
            }
        }

        double eps;
        MPI_Allreduce(&loc_eps, &eps, 1, MPI_DOUBLE, MPI_MAX, MPI_COMM_WORLD);
        if (rank == 0)
            printf("it=%4i   eps=%.12e\n", it, eps);
        iters = it;

        /* обмен гало: границы только что посчитанного поля (nxt) уходят
         * соседям, а на место фиктивных плоскостей nxt приходят их плоскости;
         * после перестановки cur — свежее поле с валидным гало */
        halo_exchange(nxt, nk, rank, size);
        {
            double *tmp = cur; cur = nxt; nxt = tmp;
        }

        if (eps < maxeps) break;
    }

    /* ---- verify: каждый процесс суммирует свой участок, затем Allreduce(SUM).
     * Формула term-by-term как в последовательной версии. */
    double loc_s = 0.;
    for (int k = k0; k < k1; k++) {
        int lk = k - k0 + 1;
        const double *pl = PLANE(cur, lk);
        for (int j = 0; j < N; j++) {
            const double *row = pl + (size_t)j * N;
            for (int i = 0; i < N; i++)
                loc_s += row[i] * (i + 1) * (j + 1) * (k + 1)
                       / ((double)N * N * N);
        }
    }
    double S;
    MPI_Allreduce(&loc_s, &S, 1, MPI_DOUBLE, MPI_SUM, MPI_COMM_WORLD);

    double t_end = MPI_Wtime();
    double elapsed = t_end - t_start;
    double t_max;
    MPI_Allreduce(&elapsed, &t_max, 1, MPI_DOUBLE, MPI_MAX, MPI_COMM_WORLD);

    if (rank == 0) {
        printf("S=%.12e\n", S);
        printf("# MPI meta: procs=%d itmax=%d iters=%d T=%.6f\n",
               size, itmax, iters, t_max);
    }

#if COEFF_TABLES
    free(tcx); free(tcy); free(tcz); free(tsz);
    free(tcosz); free(tsin3z); free(tcosx); free(teR2);
#endif
    free(cut);
    free(cur);
    free(nxt);
    MPI_Finalize();
    return 0;
}