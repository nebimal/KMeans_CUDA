#include "kmeans.hpp"
#include "argparse.hpp"
#include "operators.hpp"
#include <cstdio>
#include <cuda_runtime.h>
#include <thrust/host_vector.h>
#include <thrust/device_vector.h>
#include <thrust/transform.h>
#include <thrust/sort.h>
#include <thrust/reduce.h>
#include <thrust/sequence.h>
#include <thrust/functional.h>
#include <thrust/iterator/counting_iterator.h>
#include <thrust/iterator/constant_iterator.h>
#include <thrust/iterator/transform_iterator.h>

// Same idea as squaredDistance_CUDA, but written with raw pointers so it can be
// called from inside a functor (device_vectors can't be used inside device code).
__host__ __device__ static double squaredDistance_Thrust(const double* a, const double* b, int dim)
{
    double s = 0;
    for (int i = 0; i < dim; i++) {
        double d = a[i] - b[i];
        s += d * d;
    }
    return s;
}

//  2nd Step: Map each point to it's nearest centroid.
//  Functor: Thrust calls operator() once for every point index i, and stores what it returns.
//  This is the body of the "for each point" loop, like nearestCentroid_CUDA.
struct nearestCentroid_Thrust
{
    const double* points;       // raw device pointers (flattened: [i * dims + d])
    const double* centroids;
    int k;
    int dims;

    nearestCentroid_Thrust(const double* p, const double* c, int k_, int dims_)
        : points(p), centroids(c), k(k_), dims(dims_) {}

    __host__ __device__ int operator()(int i) const
    {
        int minIndex = 0;
        double best = squaredDistance_Thrust(&points[i * dims], &centroids[0], dims);
        for (int j = 1; j < k; j++)       // For each centroid.
        {
            double dsq = squaredDistance_Thrust(&points[i * dims], &centroids[j * dims], dims);
            if (dsq < best)
            {
                best = dsq;
                minIndex = j; // The centroid with the smallest distance from the point.
            }
        }
        return minIndex;
    }
};

// Step 3a helper: for sorted position p, return coordinate "d" of the point that sits there.
// (After sorting the point indices by label, points of the same cluster are next to each other.)
struct sortedCoordinate_Thrust
{
    const double* points;
    const int* sortedIndex;     // point index at each sorted position
    int dims;
    int d;                      // which coordinate to read

    sortedCoordinate_Thrust(const double* p, const int* idx, int dims_, int d_)
        : points(p), sortedIndex(idx), dims(dims_), d(d_) {}

    __host__ __device__ double operator()(int p) const
    {
        return points[sortedIndex[p] * dims + d];
    }
};

// Step 3b: Convert coordinate sums into averages.
// Functor: called once per centroid c. Returns how far that centroid moved.
// sums is stored coordinate-major: sums[d * k + c].
struct centroidsAverage_Thrust
{
    double* centroids;
    const double* sums;
    const int* counts;
    int k;
    int dims;

    centroidsAverage_Thrust(double* c, const double* s, const int* n, int k_, int dims_)
        : centroids(c), sums(s), counts(n), k(k_), dims(dims_) {}

    __host__ __device__ double operator()(int c) const
    {
        double move = 0;
        if (counts[c] > 0) {   // Keep the previous center if no points assigned.
            for (int d = 0; d < dims; d++) {
                double newVal = sums[d * k + c] / counts[c];
                double diff = newVal - centroids[c * dims + d];
                move += diff * diff;
                centroids[c * dims + d] = newVal;
            }
        }
        return sqrt(move);   // Euclidean distance this centroid moved
    }
};

// Step 3: Calculate Mean of All Points Assigned to a Centroid.
// GroupBy-Aggregate: sort the point indices by label, then reduce_by_key adds up each group.
// Returns the largest distance any centroid moved, for the convergence check.
double centroidsMean_Thrust(const thrust::device_vector<double>& d_points,
                            const thrust::device_vector<int>& d_labels,
                            thrust::device_vector<double>& d_centroids,
                            thrust::device_vector<double>& d_sums,
                            thrust::device_vector<int>& d_counts,
                            thrust::device_vector<int>& d_keys,
                            thrust::device_vector<int>& d_sortedIndex,
                            thrust::device_vector<int>& d_outKeys,
                            thrust::device_vector<double>& d_outSums,
                            thrust::device_vector<int>& d_outCounts,
                            thrust::device_vector<double>& d_moves,
                            int num_points, int k, int dims)
{
    // Sort a copy of the labels (the sort reorders its keys, and we still need the
    // original labels for the output). The values carried along are the point indices.
    thrust::copy(d_labels.begin(), d_labels.end(), d_keys.begin());
    thrust::sequence(d_sortedIndex.begin(), d_sortedIndex.end());
    thrust::stable_sort_by_key(d_keys.begin(), d_keys.end(), d_sortedIndex.begin());

    // Start the sums and counts at zero (clusters with no points stay zero).
    thrust::fill(d_sums.begin(), d_sums.end(), 0.0);
    thrust::fill(d_counts.begin(), d_counts.end(), 0);

    // Counts: add up a 1 for every point, grouped by label.
    // reduce_by_key only outputs clusters that appear, so "scatter" puts each count
    // back at its cluster's slot.
    auto endCounts = thrust::reduce_by_key(d_keys.begin(), d_keys.end(),
                                           thrust::constant_iterator<int>(1),
                                           d_outKeys.begin(), d_outCounts.begin());
    int groups = static_cast<int>(endCounts.first - d_outKeys.begin());
    thrust::scatter(d_outCounts.begin(), d_outCounts.begin() + groups,
                    d_outKeys.begin(), d_counts.begin());

    // Sums: one reduce_by_key per coordinate.
    for (int d = 0; d < dims; d++) {
        auto values = thrust::make_transform_iterator(
            thrust::counting_iterator<int>(0),
            sortedCoordinate_Thrust(thrust::raw_pointer_cast(d_points.data()),
                                    thrust::raw_pointer_cast(d_sortedIndex.data()),
                                    dims, d));
        thrust::reduce_by_key(d_keys.begin(), d_keys.end(), values,
                              d_outKeys.begin(), d_outSums.begin());
        thrust::scatter(d_outSums.begin(), d_outSums.begin() + groups,
                        d_outKeys.begin(), d_sums.begin() + d * k);
    }

    // Averages, and how far each centroid moved.
    thrust::transform(thrust::counting_iterator<int>(0),
                      thrust::counting_iterator<int>(k),
                      d_moves.begin(),
                      centroidsAverage_Thrust(thrust::raw_pointer_cast(d_centroids.data()),
                                              thrust::raw_pointer_cast(d_sums.data()),
                                              thrust::raw_pointer_cast(d_counts.data()),
                                              k, dims));

    // Largest movement.
    return thrust::reduce(d_moves.begin(), d_moves.end(), 0.0, thrust::maximum<double>());
}

// Thrust version: same steps as kmeans(), but Steps 2-3 run on the GPU through Thrust.
void kmeans_thrust(struct options_t* opts) {

    int num_points = static_cast<int>(points.size());
    int k = opts->num_cluster;
    int dims = opts->dims;

    // Step 1: Initialize Centroids (same function as the sequential version)
    randomCentroids(k, num_points, opts->seed);

    // Flatten points and centroids: [i][d] -> [i * dims + d]
    thrust::host_vector<double> h_points(num_points * dims);
    for (int i = 0; i < num_points; i++)
        for (int d = 0; d < dims; d++)
            h_points[i * dims + d] = points[i][d];

    thrust::host_vector<double> h_centroids(k * dims);
    for (int c = 0; c < k; c++)
        for (int d = 0; d < dims; d++)
            h_centroids[c * dims + d] = centroids[c][d];

    // device_vectors allocate GPU memory and copy the data over (no cudaMalloc/cudaMemcpy).
    thrust::device_vector<double> d_points = h_points;
    thrust::device_vector<double> d_centroids = h_centroids;
    thrust::device_vector<int> d_labels(num_points);

    // Work arrays used by Step 3
    thrust::device_vector<double> d_sums(k * dims);        // sums[d * k + c]
    thrust::device_vector<int> d_counts(k);
    thrust::device_vector<int> d_keys(num_points);         // copy of labels, gets sorted
    thrust::device_vector<int> d_sortedIndex(num_points);  // point indices, sorted by label
    thrust::device_vector<int> d_outKeys(k);               // reduce_by_key outputs (at most k groups)
    thrust::device_vector<double> d_outSums(k);
    thrust::device_vector<int> d_outCounts(k);
    thrust::device_vector<double> d_moves(k);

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
        thrust::transform(thrust::counting_iterator<int>(0),
                          thrust::counting_iterator<int>(num_points),
                          d_labels.begin(),
                          nearestCentroid_Thrust(thrust::raw_pointer_cast(d_points.data()),
                                                 thrust::raw_pointer_cast(d_centroids.data()),
                                                 k, dims));

        // Step 3: Calculate Mean of All Points Assigned to a Centroid (returns how far they moved).
        double maxMove = centroidsMean_Thrust(d_points, d_labels, d_centroids,
                                              d_sums, d_counts, d_keys, d_sortedIndex,
                                              d_outKeys, d_outSums, d_outCounts, d_moves,
                                              num_points, k, dims);

        // Step 4: Repeat Steps 2 and 3 Until the Centroids Stop Moving.
        if (maxMove < opts->threshold || iterations >= opts->max_num_iter)
            done = true;
    }

    cudaEventRecord(stop);
    cudaEventSynchronize(stop);
    float ms = 0;
    cudaEventElapsedTime(&ms, start, stop);
    printf("%d,%lf\n", iterations, ms / iterations);

    // Copy results back (plain assignment) and unflatten into the same variables the sequential version uses
    h_centroids = d_centroids;
    thrust::host_vector<int> h_labels = d_labels;

    for (int c = 0; c < k; c++)
        for (int d = 0; d < dims; d++)
            centroids[c][d] = h_centroids[c * dims + d];
    centroidAssigner.assign(h_labels.begin(), h_labels.end());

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

    cudaEventDestroy(start); cudaEventDestroy(stop);
    // device_vectors free their own GPU memory when they go out of scope.
}