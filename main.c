#include <math.h>
#include <stdlib.h>
#include <stdio.h>

#define Max(a,b) ((a)>(b)?(a):(b))
#define Min(a,b) ((a)<(b)?(a):(b))
#ifndef N
#define N (2*2*2*2*2*2+2)
#endif
#ifndef ITMAX
#define ITMAX 100
#endif

double maxeps = 1e-8;
int itmax = ITMAX;
int i, j, k;
double eps;
double A[3*N][2*N][N];

static inline int Active(int i, int j, int k) {
    double x = (double)i / (N - 1);
    double y = (double)j / (N - 1);
    double z = (double)k / (N - 1);
    double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
    return i > 0 && j > 0 && k > 0 &&
        i < N - 1 && j < N - 1 && k < N - 1 &&
        r2 > 0.035 && r2 < 0.22 &&
        k > N / 5 && k < 4 * N / 5;
}

void init(void);
void relax(void);
void verify(void);

int main(void)
{
    int it;
    #pragma omp parallel
    #pragma omp single
    {
        init();
        for (it = 1; it <= itmax; it++)
        {
            eps = 0.;
            relax();
            printf("it=%4i   eps=%.12e\n", it, eps);
            if (eps < maxeps) break;
        }
    }

    verify();
    return 0;
}

void init(void)
{
    #pragma omp taskloop collapse(2) \
        default(none) shared(A) firstprivate(i) 
    for (k = 0; k < N; ++k)
    for (j = 0; j < N; ++j)
    for (i = 0; i < N; ++i)
    {
        int h = i + j + k;
        double x = (double)i / (N - 1);
        double y = (double)j / (N - 1);
        double z = (double)k / (N - 1);
        double r2 = (x-0.5)*(x-0.5) + (y-0.5)*(y-0.5);
        if (!Active(i, j, k))
            A[h][j][i] = 0.1 + 0.25 * exp(-r2) * cos(z);
        else
            A[h][j][i] = 0.7 * (2.0 + sin(3.0*z) + cos(x))
                    + 0.3 * A[h-1][j][i-1];   // (i-1,j,k) -> h-1
    }
    #pragma omp taskwait
}

void relax(void)
{
    {
        // активные ячейки: 1..N-2 по каждой оси, h от 3 до 3*(N-2)
        int h;
        for (h = 3; h <= 3*(N-2); ++h) {
            int jlo = Max(1,   h - 2*(N-2));
            int jhi = Min(N-2, h - 2);

            for (j = jlo; j <= jhi; j++) {
                int ilo = Max(1,   h - j - (N-2));
                int ihi = Min(N-2, h - j - 1);
                if (ilo > ihi) continue;
                int len = ihi - ilo + 1;

                #pragma omp task firstprivate(h, j, i, ilo, ihi) \
                    depend(in: A[h-1][j][0], A[h-1][j-1][0]) \
                    depend(inout: A[h][j][0])
                {
                    double loc = 0.;
                    for (i = ilo; i <= ihi; i++) {
                        int k = h - i - j;
                        if (!Active(i, j, k)) continue;

                        double x = (double)i / (N-1);
                        double y = (double)j / (N-1);
                        double z = (double)k / (N-1);
                        double cx = 1.0 + 0.1 * cos(x);
                        double cy = 0.8 + 0.1 * sin(y);
                        double cz = 0.6 + 0.1 * exp(-z);

                        double old = A[h][j][i];
                        double b = (cx * (A[h-1][j][i-1] + A[h+1][j][i+1])
                                + cy * (A[h-1][j-1][i] + A[h+1][j+1][i])
                                + cz * (A[h-1][j][i]   + A[h+1][j][i])
                                + 0.4 * sin(z) * cos(x + y))
                                / (2.0 * (cx + cy + cz) + 0.4);
                        A[h][j][i] = old + 0.79 * (b - old);
                        loc = Max(loc, fabs(A[h][j][i] - old));
                    }
                    #pragma omp critical(eps_upd)
                    eps = Max(eps, loc);
                }
            }
            // неявный барьер в конце omp for
        }
    }

    #pragma omp taskwait
}

double s = 0.;
void verify(void)
{
    // no data dependancy
    #pragma omp parallel for collapse(3) reduction(+:s)
    for (k = 0; k < N; k++)
    for (j = 0; j < N; j++)
    for (i = 0; i < N; i++)
        s += A[k + i + j][j][i] * (i + 1) * (j + 1) * (k + 1)
            / ((double)N * N * N);
    printf("S=%.12e\n", s);
}

