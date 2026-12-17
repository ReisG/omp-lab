#include <math.h>
#include <stdlib.h>
#include <stdio.h>
#include <mpi.h>

#define Max(a, b) ((a) > (b) ? (a) : (b))

#ifndef N
#define N (2 * 2 * 2 * 2 * 2 * 2 + 2)
#endif
#ifndef ITMAX
#define ITMAX 100
#endif

int rank, worldsize;
int box_amount;

double maxeps = 1e-8;
int itmax = ITMAX;
double eps;

// Локальные слои процесса: A[k / worldsize][j * N + i]
double **A = NULL;
// Правые призрачные слои (k + 1): инициализируются локально, обновляются на месте через MPI_Irecv
double **right_ghost = NULL;
// Неизменная граница k = 0 (нужна только владельцу k = 1, т.е. rank == 1)
double *slice_zero = NULL;
// Массив запросов для неблокирующих обменов одной итерации
MPI_Request *reqs = NULL;

#define index(arr, j, i) ((arr)[(j) * N + (i)])
#define AAccess(k, j, i) (index(A[(k) / worldsize], j, i))

static inline int Active(int i, int j, int k)
{
    double x = (double)i / (N - 1);
    double y = (double)j / (N - 1);
    double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
    return i > 0 && j > 0 && k > 0 &&
           i < N - 1 && j < N - 1 && k < N - 1 &&
           r2 > 0.035 && r2 < 0.22 &&
           k > N / 5 && k < 4 * N / 5;
}

static void init_slice(double *slice, int k);
static inline double update_row(int k, int j, const double *left, const double *right);
void init(void);
void relax(void);
void verify(void);

int main(int argc, char **argv)
{
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &worldsize);

    box_amount = (N / worldsize) + (N % worldsize > rank ? 1 : 0);

    if (box_amount > 0) {
        A = calloc((size_t)box_amount, sizeof(*A));
        for (int b = 0; b < box_amount; ++b) {
            A[b] = calloc((size_t)N * N, sizeof(**A));
        }

        if (worldsize > 1 && N > 2) {
            right_ghost = calloc((size_t)box_amount, sizeof(*right_ghost));
            for (int k = rank; k < N; k += worldsize) {
                if (k >= 1 && k <= N - 2) {
                    right_ghost[k / worldsize] = calloc((size_t)N * N, sizeof(**right_ghost));
                }
            }
            if (rank == 1) {
                slice_zero = calloc((size_t)N * N, sizeof(*slice_zero));
            }
            // На каждую внутреннюю строку каждого слоя максимум 3 запроса:
            // 1 MPI_Irecv (right_ghost) + 2 MPI_Isend (вправо и влево)
            reqs = malloc((size_t)3 * box_amount * (N - 2) * sizeof(*reqs));
        }
    }

    init();

    for (int it = 1; it <= itmax; it++) {
        relax();
        if (rank == 0) {
            printf("it=%4i   eps=%.12e\n", it, eps);
        }
        if (eps < maxeps) break;
    }

    verify();

    if (A) {
        for (int b = 0; b < box_amount; ++b) free(A[b]);
        free(A);
    }
    if (right_ghost) {
        for (int b = 0; b < box_amount; ++b) free(right_ghost[b]);
        free(right_ghost);
    }
    free(slice_zero);
    free(reqs);

    MPI_Finalize();
    return 0;
}

static void init_slice(double *slice, int k)
{
    double z = (double)k / (N - 1);
    for (int j = 0; j < N; j++) {
        double y = (double)j / (N - 1);
        for (int i = 0; i < N; i++) {
            double x = (double)i / (N - 1);
            double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
            if (!Active(i, j, k))
                index(slice, j, i) = 0.1 + 0.25 * exp(-r2) * cos(z);
            else
                index(slice, j, i) = 0.7 * (2.0 + sin(3.0 * z) + cos(x))
                                   + 0.3 * index(slice, j, i - 1);
        }
    }
}

void init(void)
{
    for (int k = rank; k < N; k += worldsize) {
        int loc = k / worldsize;
        init_slice(A[loc], k);
        if (worldsize > 1 && k >= 1 && k <= N - 2) {
            init_slice(right_ghost[loc], k + 1);
        }
    }
    if (worldsize > 1 && N > 2 && rank == 1) {
        init_slice(slice_zero, 0);
    }
}

static inline double update_row(int k, int j, const double *left, const double *right)
{
    double row_eps = 0.0;
    double y = (double)j / (N - 1);
    double z = (double)k / (N - 1);
    double cy = 0.8 + 0.1 * sin(y);
    double cz = 0.6 + 0.1 * exp(-z);

    for (int i = 1; i < N - 1; i++) {
        if (!Active(i, j, k)) continue;

        double x = (double)i / (N - 1);
        double cx = 1.0 + 0.1 * cos(x);
        double old = AAccess(k, j, i);
        double b = (cx * (AAccess(k, j, i - 1) + AAccess(k, j, i + 1))
                  + cy * (AAccess(k, j - 1, i) + AAccess(k, j + 1, i))
                  + cz * (left[i - 1] + right[i - 1])
                  + 0.4 * sin(z) * cos(x + y))
                  / (2.0 * (cx + cy + cz) + 0.4);
        AAccess(k, j, i) = old + 0.79 * (b - old);
        row_eps = Max(row_eps, fabs(AAccess(k, j, i) - old));
    }
    return row_eps;
}

void relax(void)
{
    double local_eps = 0.0;
    if (N <= 2) {
        eps = 0.0;
        return;
    }

    if (worldsize == 1) {
        for (int k = 1; k < N - 1; k++) {
            for (int j = 1; j < N - 1; j++) {
                local_eps = Max(local_eps,
                    update_row(k, j, &A[k - 1][j * N + 1], &A[k + 1][j * N + 1]));
            }
        }
        eps = local_eps;
        return;
    }

    int left_rank  = (rank + worldsize - 1) % worldsize;
    int right_rank = (rank + 1) % worldsize;

    double left[N - 2];
    int req_cnt = 0;

    for (int k = rank; k < N; k += worldsize) {
        if (k == 0 || k == N - 1) continue;
        int loc = k / worldsize;

        for (int j = 1; j < N - 1; j++) {
            const double *lptr;
            if (k == 1) {
                lptr = &slice_zero[j * N + 1];
            } else {
                MPI_Recv(left, N - 2, MPI_DOUBLE, left_rank, j,
                         MPI_COMM_WORLD, MPI_STATUS_IGNORE);
                lptr = left;
            }

            local_eps = Max(local_eps,
                update_row(k, j, lptr, &right_ghost[loc][j * N + 1]));

            // Старая строка right_ghost[loc][j] отработала:
            // ставим приём новой версии (для итерации it + 1) и шлём нашу строку вправо
            if (k < N - 2) {
                MPI_Irecv(&right_ghost[loc][j * N + 1], N - 2, MPI_DOUBLE,
                          right_rank, N + j, MPI_COMM_WORLD, &reqs[req_cnt++]);
                MPI_Isend(&A[loc][j * N + 1], N - 2, MPI_DOUBLE,
                          right_rank, j, MPI_COMM_WORLD, &reqs[req_cnt++]);
            }

            // Отправляем посчитанную строку влево — в right_ghost соседа (k - 1)
            if (k > 1) {
                MPI_Isend(&A[loc][j * N + 1], N - 2, MPI_DOUBLE,
                          left_rank, N + j, MPI_COMM_WORLD, &reqs[req_cnt++]);
            }
        }
    }

    if (req_cnt > 0) {
        MPI_Waitall(req_cnt, reqs, MPI_STATUSES_IGNORE);
    }

    MPI_Allreduce(&local_eps, &eps, 1, MPI_DOUBLE, MPI_MAX, MPI_COMM_WORLD);
}

void verify(void)
{
    double local_s = 0.0;
    double s = 0.0;
    double denom = (double)N * N * N;

    for (int k = rank; k < N; k += worldsize) {
        for (int j = 0; j < N; j++) {
            for (int i = 0; i < N; i++) {
                local_s += AAccess(k, j, i) * (i + 1) * (j + 1) * (k + 1) / denom;
            }
        }
    }

    MPI_Reduce(&local_s, &s, 1, MPI_DOUBLE, MPI_SUM, 0, MPI_COMM_WORLD);
    if (rank == 0) {
        printf("S=%.12e\n", s);
    }
}