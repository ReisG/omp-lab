#include <math.h>
#include <stdlib.h>
#include <stdio.h>

// MPI section
#include <mpi.h>
int rank, worldsize;
// -------------

#define Max(a,b) ((a)>(b)?(a):(b))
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
// A[k][j][i]
// double A[N][N][N];
double **A; // A[k_i][j][i]
#define index(A, j, i) ((A)[(j) * N + (i)])
#define AAccess(k, j, i) (index(A[k / worldsize], j, i))

int box_amount;

inline int Active(int i, int j, int k) {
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

int main(int argc, char **argv)
{
    // Initing MPI
    MPI_Init(&argc, &argv);

    // getting current proccess id and nubmer of proccesses run
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &worldsize);

    // maintaining needed part of array only
    // in proccess that uses it regularly
    // so we need to maintain local memory for that
    // we will allocate it

    // how many data boxes I have to maintain
    // in this proccess
    int box_amount = (N / worldsize) + (N % worldsize > rank);
    // this boxes are of size N
    A = calloc(box_amount, sizeof(*A));
    // I intentinally don't use non-continuous memory segment
    // to ease OS burden to find me big continuous memory segment
    // They are not going to be used one after another
    // so cache doesn't help here
    for (i = 0; i < box_amount; ++i) {
        A = calloc(N * N, sizeof(**A));
    }

    int it;
    init();
    for (it = 1; it <= itmax; it++)
    {
        eps = 0.;
        relax();
        printf("it=%4i   eps=%.12e\n", it, eps);
        if (eps < maxeps) break;
    }
    verify();
    
    // finalizing MPI sessision
    MPI_Finalize();
    return 0;
}

/*
    Just initing array. No sync needed
    store information in own processes memeory
*/
void init(void)
{
    for (k = rank; k < N; k += worldsize)
    for (j = 0; j < N; j++)
    for (i = 0; i < N; i++)
    {
        double x = (double)i / (N - 1);
        double y = (double)j / (N - 1);
        double z = (double)k / (N - 1);
        double r2 = (x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5);
        if (!Active(i, j, k))
            AAccess(k, j, i) = 0.1 + 0.25 * exp(-r2) * cos(z);
        else
            AAccess(k, j, i) = 0.7 * (2.0 + sin(3.0 * z) + cos(x))
                        + 0.3 * AAccess(k, j, i - 1);
    }
}

void relax(void)
{
    // THINK FOR THE BORDER CONDITIONS (
    // are all proccesses involved (maybe worldsize > N)
    // is there proccesses that capture k = 1 of 0th proccess?
    // )
    // prepare ghost data
    double left[N], right[N];
    // first things first send
    // we need to init data for j = 0
    MPI_REQUEST pre_rs, zero_snd;
    if (rank != 0) MPI_ISend(A[0][0], N, MPI_DOUBLE, (rank + worldsize - 1) % worldsize,
        0, MPI_COMM_WORLD, &pre_rs);
    
    // gether right position
    // this barrier syncronisation might have been illiminated
    // but I leave it here for now to make it easier for me
    MPI_Recv(right, N, MPI_DOUBLE, (rank + 1) % worldsize, 0, MPI_COMM_WORLD);

    MPI_REQUEST requests_right[N * 2];
    MPI_REQUEST loading_requests[N];
    // want to make 
    // sure zero element to used and remain simple addressing
    MPI_REQUEST *requests_left = &requests_right[N - 1 + (-1)];
    for (k = 0; k < N - 1; k += worldsize)
    {
        for (j = 1; j < N - 1; j++) {
            // right must be old, left must be brand new
            // this must be syncronized. No need to make it async because
            // it will be soon used
            MPI_Recv(left, N, MPI_DOUBLE, (rank + worldsize - 1) % worldsize, 
                j,
                MPI_COMM_WORLD, MPI_STATUS_IGNORE);
            for (i = 1; i < N - 1; i++)
            {
                double x, y, z, cx, cy, cz, old, b;
                if (!Active(i, j, k)) continue;

                x = (double)i / (N - 1);
                y = (double)j / (N - 1);
                z = (double)k / (N - 1);
                cx = 1.0 + 0.1 * cos(x);
                cy = 0.8 + 0.1 * sin(y);
                cz = 0.6 + 0.1 * exp(-z);
                old = AAccess(k, j, i);
                b = (cx * (AAccess(k, j, i - 1) + AAccess(k, j, i + 1))
                    + cy * (AAccess(k, j - 1, i) + AAccess(k, j + 1, i))
                    + cz * (left[i] + right[i]) // DANGER ZONE
                    + 0.4 * sin(z) * cos(x + y)) / (2.0 * (cx + cy + cz) + 0.4);
                AAccess(k, j, i) = old + 0.79 * (b - old);
                eps = Max(eps, fabs(AAccess(k, j, i) - old));
            }
            // i have already used right, I need new "old"
            // value to be loaded in
            // I am ready to recv it signaling MPI this fact
            MPI_IRecv(right, N, MPI_DOUBLE, (rank + 1) % worldsize,
                j,
                MPI_COMM_WORLD, &loading_requests[j]);

            // sending to neighbour
            if (k + 1 < N - 1) {
                MPI_ISend(A[k / worldsize][j], N, MPI_DOUBLE, (rank + 1) % worldsize, 
                    j, // id of iteration. allow us to not to block until layer is fully proccessed
                    MPI_COMM_WORLD, &requests_right[j]);
            }
            if (k - 1 > 0) {
                MPI_ISend(A[k / worldsize][j], N, MPI_DOUBLE, (rank + worldsize - 1) % worldsize,
                    j,
                    MPI_COMM_WORLD, &requests_left[j]);
            }
        }

        // wait for all messages to be sent
        // before we enter next epoch
        MPI_Waitall((N - 2) * 2, &requests_right[1], MPI_STATUSES_IGNORE);
        MPI_Waitall(N - 2, &loading_requests[1], MPI_STATUSES_IGNORE);
        if (rank != 0) MPI_Wait(pre_rs, MPI_IGNORE_STATUS); // must it be here? Or it must be somewhere else? Right after recv???
        // in fact I know for sure that this exchange has definitelly already completed.
        // Is there any point to ask MPI for it in a middle of calculations
        // in case it shits in this buffer??
        //...
        // wait that zero proccess makes it out alive
        if (rank == 0) MPI_Wait(zero_snd, MPI_IGNORE_STATUS);
    }
}

void verify(void)
{
    double s = 0.;
    for (k = 0; k < N; k++)
    for (j = 0; j < N; j++)
    for (i = 0; i < N; i++)
        s += AAccess(k, j, i) * (i + 1) * (j + 1) * (k + 1)
             / ((double)N * N * N);
    printf("S=%.12e\n", s);
}
