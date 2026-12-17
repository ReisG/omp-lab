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
 * --------------------------------------------------------------------
 * Функции-коэффициенты и макрос COEFF_TABLES.
 *
 * Все вычисления коэффициентов (cx(i), cy(j), cz(k), sin(z), cos(x+y)
 * и составляющие инициализации exp(-r2), cos(z), sin(3z), cos(x))
 * обёрнуты в inline-функции cx_of/cy_of/cz_of/...; циклы программы
 * вызывают только обёртки и не знают, откуда берутся значения.
 *
 * Макрос COEFF_TABLES выбирает реализацию обёрток:
 *   - макрос ОПРЕДЕЛЁН  (-DCOEFF_TABLES): значения один раз
 *     предподсчитаны в статические таблицы T_cx, T_cy, ... (их
 *     объявление и заполнение coeff_tables_build существуют только
 *     в этой ветке), обёртки просто читают таблицы;
 *   - макрос НЕ определён: обёртки вычисляют sin/cos/exp напрямую,
 *     ровно как в исходной последовательной программе.
 *
 * В обоих вариантах обёртки возвращают побитово одинаковые значения
 * (выражения те же, число вычислений другое), поэтому вывод программы
 * (трасса eps и S) от макроса не зависит — это проверяет
 * check_correctness.sh. Для включения таблиц компилируйте с
 * -DCOEFF_TABLES (без значения; -DCOEFF_TABLES=0 запретит сборкой).
 * --------------------------------------------------------------------
 *
 * Сборка:   mpicc -O3 -DN=<N> [-DCOEFF_TABLES] main.c -o prog -lm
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

#ifndef N
#define N (2*2*2*2*2*2+2)
#endif
#ifndef ITMAX
#define ITMAX 100
#endif
#ifndef WEIGHT_ACTIVE
#define WEIGHT_ACTIVE 1000   /* вес активной плоскости при распределении k */
#endif

#ifdef COEFF_TABLES
#if COEFF_TABLES + 0 == 0
#error "COEFF_TABLES=0 не отключает таблицы: чтобы отключить, вовсе убери -DCOEFF_TABLES из командной строки"
#endif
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

/* ====================================================================
 * Обёртки функций-коэффициентов. Тело программы вызывает только их.
 * cos(x+y) одинаков в обоих вариантах (таблицы для него нет).
 * ==================================================================== */
static inline double cosxy_of(int i, int j)
{
    double x = (double)i / (N - 1);
    double y = (double)j / (N - 1);
    return cos(x + y);
}

#ifdef COEFF_TABLES
/* ---- ветка «таблицы»: статические массивы существуют только здесь ---- */

static double T_cx[N], T_cy[N], T_cz[N], T_sinz[N];
static double T_cosz[N], T_sin3z[N], T_cosx[N];
static double T_er2[N * N];

/* единственный вызов из main: один раз заполняет все таблицы */
static void coeff_tables_build(void)
{
    for (int t = 0; t < N; t++) {
        double v = (double)t / (N - 1);
        T_cx[t]     = 1.0 + 0.1 * cos(v);
        T_cy[t]     = 0.8 + 0.1 * sin(v);
        T_cz[t]     = 0.6 + 0.1 * exp(-v);
        T_sinz[t]   = sin(v);
        T_cosz[t]   = cos(v);
        T_sin3z[t]  = sin(3.0 * v);
        T_cosx[t]   = cos(v);
    }
    for (int j = 0; j < N; j++) {
        double y = (double)j / (N - 1);
        for (int i = 0; i < N; i++) {
            double x = (double)i / (N - 1);
            double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
            T_er2[j * N + i] = exp(-r2);
        }
    }
}

static inline double cx_of(int i)         { return T_cx[i]; }
static inline double cy_of(int j)         { return T_cy[j]; }
static inline double cz_of(int k)         { return T_cz[k]; }
static inline double sinz_of(int k)       { return T_sinz[k]; }
static inline double cosz_of(int k)       { return T_cosz[k]; }
static inline double sin3z_of(int k)      { return T_sin3z[k]; }
static inline double cosx_of(int i)       { return T_cosx[i]; }
static inline double er2_of(int i, int j) { return T_er2[j * N + i]; }

#else
/* ---- ветка «напрямую»: те же формулы, что в исходной программе ---- */

/* нечего предподсчитывать — пустая заглушка, чтобы вызов в main
   оставался безусловным */
static void coeff_tables_build(void) { }

static inline double cx_of(int i)
{
    double x = (double)i / (N - 1);
    return 1.0 + 0.1 * cos(x);
}
static inline double cy_of(int j)
{
    double y = (double)j / (N - 1);
    return 0.8 + 0.1 * sin(y);
}
static inline double cz_of(int k)
{
    double z = (double)k / (N - 1);
    return 0.6 + 0.1 * exp(-z);
}
static inline double sinz_of(int k)
{
    double z = (double)k / (N - 1);
    return sin(z);
}
static inline double cosz_of(int k)
{
    double z = (double)k / (N - 1);
    return cos(z);
}
static inline double sin3z_of(int k)
{
    double z = (double)k / (N - 1);
    return sin(3.0 * z);
}
static inline double cosx_of(int i)
{
    double x = (double)i / (N - 1);
    return cos(x);
}
static inline double er2_of(int i, int j)
{
    double x = (double)i / (N - 1);
    double y = (double)j / (N - 1);
    double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
    return exp(-r2);
}
#endif /* COEFF_TABLES */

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

    /* с COEFF_TABLES заполняет статические таблицы; иначе — пустая заглушка */
    coeff_tables_build();

    double t_start = MPI_Wtime();

    /* ---- init: каждый процесс заполняет свои плоскости.
     * Значение активной ячейки зависит от A[i-1][j][k] — цепочка идёт по i
     * внутри той же плоскости, то есть полностью локально. Обмен не нужен. */
    for (int k = k0; k < k1; k++) {
        int lk = k - k0 + 1;
        double *pl = PLANE(cur, lk);
        double cosz = cosz_of(k);
        double sin3z = sin3z_of(k);
        for (int j = 0; j < N; j++) {
            double *row = pl + (size_t)j * N;
            for (int i = 0; i < N; i++) {
                if (!Active(i, j, k))
                    row[i] = 0.1 + 0.25 * er2_of(i, j) * cosz;
                else
                    row[i] = 0.7 * (2.0 + sin3z + cosx_of(i)) + 0.3 * row[i - 1];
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

            double cz = cz_of(k);
            double sz = sinz_of(k);
            const double *Pm = PLANE(cur, lk - 1);   /* плоскость k-1 */
            const double *P0 = PLANE(cur, lk);       /* плоскость k   */
            const double *Pp = PLANE(cur, lk + 1);   /* плоскость k+1 */
            double *Out = PLANE(nxt, lk);

            for (int j = 1; j < N - 1; j++) {
                double cy = cy_of(j);
                const double *rjm = P0 + (size_t)(j - 1) * N;
                const double *r0  = P0 + (size_t)j * N;
                const double *rjp = P0 + (size_t)(j + 1) * N;
                const double *rmm = Pm + (size_t)j * N;
                const double *rmp = Pp + (size_t)j * N;
                double *ro = Out + (size_t)j * N;

                for (int i = 1; i < N - 1; i++) {
                    if (!Active(i, j, k)) continue;

                    double cx = cx_of(i);
                    double old = r0[i];
                    double b = (cx * (r0[i - 1] + r0[i + 1])
                            + cy * (rjm[i] + rjp[i])
                            + cz * (rmm[i] + rmp[i])
                            + 0.4 * sz * cosxy_of(i, j))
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

    free(cut);
    free(cur);
    free(nxt);
    MPI_Finalize();
    return 0;
}