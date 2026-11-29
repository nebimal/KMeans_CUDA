#include "kmeans.hpp"
#include "argparse.hpp"
#include "operators.hpp"
#include <cmath>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cuda.h>
#include <cuda_runtime.h>

#define THREADS_PER_BLOCK 256
#define MAX_SHARED_BYTES (48 * 1024)   // default shared memory available per block

__device__ static double squaredDistance_CUDA(const double* a, const double* b, int dim)
{
    double s = 0;
    for (int i = 0; i < dim; i++) {
        double d = a[i] - b[i];
        s += d * d;
    }
    return s;
}

//  2nd Step: Map each point to it's nearest centroid. 
__global__ void nearestCentroid_CUDA(const double* points, const double* centroids, int* centroidAssigner, int k, int num_points, int dim)
{

    int i = blockIdx.x * blockDim.x + threadIdx.x;   // this thread's point (replaces the outer for loop)
    if (i >= num_points) return;                     // extra threads do nothing


    int minIndex = 0;
    double best = squaredDistance_CUDA(&points[i * dim], &centroids[0], dim);
    for (int j = 1; j < k; j++)       // For each centroid.
    {
        double dsq = squaredDistance_CUDA(&points[i * dim], &centroids[j * dim], dim);
        if (dsq < best)
        {
            best = dsq;
            minIndex = j; // The centroid with the smallest distance from the point.
        }
    }
    centroidAssigner[i] = minIndex;
}

//  2nd Step (shared memory): same as nearestCentroid_CUDA, but each block first
//  copies the centroids into shared memory, so threads read them from fast shared
//  memory instead of global memory.
__global__ void nearestCentroid_SHMEM(const double* points, const double* centroids, int* centroidAssigner, int k, int num_points, int dim)
{
    extern __shared__ double s_centroids[];          // k * dim doubles (size set at launch)

    int i = blockIdx.x * blockDim.x + threadIdx.x;   // this thread's point
    bool active = (i < num_points);                  // mask instead of returning early

    // Load every thread in the block helps copy the centroids
    for (int idx = threadIdx.x; idx < k * dim; idx += blockDim.x) {
        s_centroids[idx] = centroids[idx];
    }
    __syncthreads();                                 // copy finished before anyone reads it

    if (active) {
        int minIndex = 0;
        double best = squaredDistance_CUDA(&points[i * dim], &s_centroids[0], dim);
        for (int j = 1; j < k; j++) {      // For each centroid.
            double dsq = squaredDistance_CUDA(&points[i * dim], &s_centroids[j * dim], dim);
            if (dsq < best) {
                best = dsq;
                minIndex = j; // The centroid with the smallest distance from the point.
            }
        }
        centroidAssigner[i] = minIndex;
    }
}

// Step 3a: Sum each coordinate of points assigned to each cluster.
// One thread per point.
__global__ void centroidsSum_CUDA(const double* points, const int* centroidAssigner,
                                  double* sums, int* counts,
                                  int num_points, int dims)
{
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= num_points) return;

    int c = centroidAssigner[i];
    atomicAdd(&counts[c], 1);
    for (int d = 0; d < dims; d++) {
        atomicAdd(&sums[c * dims + d], points[i * dims + d]);
    }
}

// Step 3a (shared memory): each block sums its own points in shared memory,
// then adds the block's totals into global memory once per value.
__global__ void centroidsSum_SHMEM(const double* points, const int* centroidAssigner,
                                   double* sums, int* counts,
                                   int num_points, int k, int dims)
{
    extern __shared__ double smem[];
    double* s_sums   = smem;                         // k * dims doubles
    int*    s_counts = (int*)&smem[k * dims];        // k ints, right after the sums

    int i = blockIdx.x * blockDim.x + threadIdx.x;
    bool active = (i < num_points);                  // mask instead of returning early

    // 1. Zero this block's shared sums and counts
    for (int idx = threadIdx.x; idx < k * dims; idx += blockDim.x) {
        s_sums[idx] = 0.0;
    }
    for (int idx = threadIdx.x; idx < k; idx += blockDim.x) {
        s_counts[idx] = 0;
    }
    __syncthreads();

    // 2. Each active thread adds its point into the block's shared totals
    if (active) {
        int c = centroidAssigner[i];
        atomicAdd(&s_counts[c], 1);
        for (int d = 0; d < dims; d++) {
            atomicAdd(&s_sums[c * dims + d], points[i * dims + d]);
        }
    }
    __syncthreads();

    // 3. Add this block's totals into global memory
    for (int idx = threadIdx.x; idx < k * dims; idx += blockDim.x) {
        atomicAdd(&sums[idx], s_sums[idx]);
    }
    for (int idx = threadIdx.x; idx < k; idx += blockDim.x) {
        atomicAdd(&counts[idx], s_counts[idx]);
    }
}

// Step 3b: Convert coordinate sums into averages.
// One thread per centroid. Also records how far each centroid moved.
__global__ void centroidsAverage_CUDA(double* centroids, const double* sums, const int* counts, double* moves, int k, int dims)
{
    int c = blockIdx.x * blockDim.x + threadIdx.x;
    if (c >= k) return;

    double move = 0;
    if (counts[c] > 0) {   // Keep the previous center if no points assigned.
        for (int d = 0; d < dims; d++) {
            double newVal = sums[c * dims + d] / counts[c];
            double diff = newVal - centroids[c * dims + d];
            move += diff * diff;
            centroids[c * dims + d] = newVal;
        }
    }
    moves[c] = sqrt(move);   // Euclidean distance this centroid moved
}

// Step 3: Calculate Mean of All Points Assigned to a Centroid.
// CPU function (no __global__) that runs both kernels.
// useShmem chooses centroidsSum_SHMEM instead of centroidsSum_CUDA.
// Returns the largest distance any centroid moved, for the convergence check.
double centroidsMean_CUDA(const double* d_points, const int* d_labels,
                          double* d_centroids, double* d_sums, int* d_counts,
                          double* d_moves, std::vector<double>& h_moves,
                          int num_points, int k, int dims, bool useShmem)
{
    // Start the sums and counts at zero (like creating them fresh on the CPU).
    cudaMemset(d_sums, 0, k * dims * sizeof(double));
    cudaMemset(d_counts, 0, k * sizeof(int));

    int pointBlocks = (num_points + THREADS_PER_BLOCK - 1) / THREADS_PER_BLOCK;
    int centroidBlocks = (k + THREADS_PER_BLOCK - 1) / THREADS_PER_BLOCK;

    if (useShmem) {
        size_t sumBytes = k * dims * sizeof(double) + k * sizeof(int);
        centroidsSum_SHMEM<<<pointBlocks, THREADS_PER_BLOCK, sumBytes>>>(
            d_points, d_labels, d_sums, d_counts, num_points, k, dims);
    } else {
        centroidsSum_CUDA<<<pointBlocks, THREADS_PER_BLOCK>>>(
            d_points, d_labels, d_sums, d_counts, num_points, dims);
    }

    // This launch starts only after every thread above has finished,
    // so the sums are complete before we divide.
    centroidsAverage_CUDA<<<centroidBlocks, THREADS_PER_BLOCK>>>(
        d_centroids, d_sums, d_counts, d_moves, k, dims);

    // Bring back just the k movement values and find the largest.
    cudaMemcpy(h_moves.data(), d_moves, k * sizeof(double), cudaMemcpyDeviceToHost);

    double maxMove = 0;
    for (int c = 0; c < k; c++) {
        if (h_moves[c] > maxMove) {
            maxMove = h_moves[c];
        }
    }
    return maxMove;
}

// CPU wrapper: same steps as kmeans(), but Steps 2-3 run on the GPU.
// Runs the basic version (--use_cuda) or the shared-memory version (--use_shmem).
void kmeans_cuda(struct options_t* opts) {

    int num_points = static_cast<int>(points.size());
    int k = opts->num_cluster;
    int dims = opts->dims;
    bool useShmem = (opts->implementation == IMPL_SHMEM);

    // Shared memory needed by the shared-memory kernels
    size_t assignBytes = k * dims * sizeof(double);
    size_t sumBytes    = k * dims * sizeof(double) + k * sizeof(int);
    if (useShmem && sumBytes > MAX_SHARED_BYTES) {
        fprintf(stderr, "k * dims too large for the shared memory version (%zu bytes > %d)\n",
                sumBytes, MAX_SHARED_BYTES);
        exit(1);
    }

    // Step 1: Initialize Centroids (same function as the sequential version)
    randomCentroids(k, num_points, opts->seed);

    // Flatten points and centroids for the GPU: [i][d] -> [i * dims + d]
    std::vector<double> h_points(num_points * dims);
    for (int i = 0; i < num_points; i++)
        for (int d = 0; d < dims; d++)
            h_points[i * dims + d] = points[i][d];

    std::vector<double> h_centroids(k * dims);
    for (int c = 0; c < k; c++)
        for (int d = 0; d < dims; d++)
            h_centroids[c * dims + d] = centroids[c][d];

    // Allocate GPU memory
    double *d_points, *d_centroids, *d_sums, *d_moves;
    int *d_labels, *d_counts;
    cudaMalloc(&d_points,    num_points * dims * sizeof(double));
    cudaMalloc(&d_centroids, k * dims * sizeof(double));
    cudaMalloc(&d_sums,      k * dims * sizeof(double));
    cudaMalloc(&d_moves,     k * sizeof(double));
    cudaMalloc(&d_labels,    num_points * sizeof(int));
    cudaMalloc(&d_counts,    k * sizeof(int));

    // Copy points and starting centroids to the GPU
    cudaMemcpy(d_points, h_points.data(), num_points * dims * sizeof(double), cudaMemcpyHostToDevice);
    cudaMemcpy(d_centroids, h_centroids.data(), k * dims * sizeof(double), cudaMemcpyHostToDevice);

    std::vector<double> h_moves(k);
    int pointBlocks = (num_points + THREADS_PER_BLOCK - 1) / THREADS_PER_BLOCK;

    // Book-Keeping
    int iterations = 0;
    bool done = false;

    cudaEvent_t start, stop;
    cudaEventCreate(&start);
    cudaEventCreate(&stop);
    cudaEventRecord(start);

    while (!done)
    {
        iterations++;

        // Step 2: Map Each Point to it's Nearest Centroid.
        if (useShmem) {
            nearestCentroid_SHMEM<<<pointBlocks, THREADS_PER_BLOCK, assignBytes>>>(
                d_points, d_centroids, d_labels, k, num_points, dims);
        } else {
            nearestCentroid_CUDA<<<pointBlocks, THREADS_PER_BLOCK>>>(
                d_points, d_centroids, d_labels, k, num_points, dims);
        }

        // Step 3: Calculate Mean of All Points Assigned to a Centroid (returns how far they moved).
        double maxMove = centroidsMean_CUDA(d_points, d_labels, d_centroids,
                                            d_sums, d_counts, d_moves, h_moves,
                                            num_points, k, dims, useShmem);

        // Step 4: Repeat Steps 2 and 3 Until the Centroids Stop Moving.
        if (maxMove < opts->threshold || iterations >= opts->max_num_iter)
            done = true;
    }

    cudaEventRecord(stop);
    cudaEventSynchronize(stop);
    float ms = 0;
    cudaEventElapsedTime(&ms, start, stop);
    printf("%d,%lf\n", iterations, ms / iterations);

    // Copy results back and unflatten into the same variables the sequential version uses
    std::vector<int> h_labels(num_points);
    cudaMemcpy(h_centroids.data(), d_centroids, k * dims * sizeof(double), cudaMemcpyDeviceToHost);
    cudaMemcpy(h_labels.data(), d_labels, num_points * sizeof(int), cudaMemcpyDeviceToHost);

    for (int c = 0; c < k; c++)
        for (int d = 0; d < dims; d++)
            centroids[c][d] = h_centroids[c * dims + d];
    centroidAssigner = h_labels;

    // Output (identical to the sequential version)
    if (opts->flag) {
        for (int c = 0; c < opts->num_cluster; ++c) {
            printf("%d ", c);
            for (int d = 0; d < opts->dims; ++d)
                printf("%lf ", centroids[c][d]);
            printf("\n");
        }
    }
    else {
        printf("clusters:");
        for (int p = 0; p < num_points; p++)
            printf(" %d", centroidAssigner[p]);
        printf("\n");
    }

    // Free GPU memory
    cudaFree(d_points); cudaFree(d_centroids); cudaFree(d_sums);
    cudaFree(d_moves);  cudaFree(d_labels);    cudaFree(d_counts);
    cudaEventDestroy(start); cudaEventDestroy(stop);
}