#include "kmeans.hpp"
#include "argparse.hpp"
#include "operators.hpp"
#include <cmath>
#include <chrono>
#include <cstdio>


static unsigned long int next = 1;
static unsigned long kmeans_rmax = 32767;
std::vector<std::vector<double>> centroids;
std::vector<int> centroidAssigner;

int kmeans_rand() {
    next = next * 1103515245 + 12345;
    return (unsigned int)(next/65536) % (kmeans_rmax+1);
}

void kmeans_srand(unsigned int seed) {
    next = seed;
}

// 1st Step: Randomly select 'k' starting points.
void randomCentroids(int k, int num_points, int seed)
{
    centroids.resize(k);
    kmeans_srand(seed);
    int index;
    for (int i = 0; i < k; i++)
    {
        index = kmeans_rand() % num_points; 
        centroids[i] = points[index];
    }
}

//  2nd Step: Map each point to it's nearest centroid. 
static double squaredDistance(const std::vector<double>& a,
                              const std::vector<double>& b, int dim)
{
    double s = 0;
    for (int i = 0; i < dim; i++) {
        double d = a[i] - b[i];
        s += d * d;
    }
    return s;
}

void nearestCentroid(int k, int num_points, int dim)
{
    centroidAssigner.assign(num_points, 0);

    // given 2048 points and 16 centroids. Double for loop I'd assume.
    for (int i = 0; i < num_points; i++)  // For each point.
    {
        int minIndex = 0;
        double best = squaredDistance(points[i], centroids[0], dim);
        for (int j = 1; j < k; j++)       // For each centroid.
        {
            double dsq = squaredDistance(points[i], centroids[j], dim);
            if (dsq < best)
            {
                best = dsq;
                minIndex = j; // The centroid with the smallest distance from the point.
            }
        }
        // Outside the for loop, we need to assign the point to the centroid with least distance.
        centroidAssigner[i] = minIndex;
    }
}

double euclideanDistance(std::vector<double>& point, std::vector<double>& centroid, int dim)
{
    double sum = 0;
    for (int i = 0; i < dim; i++) {
        double difference = point[i] - centroid[i];
        sum += difference * difference;
    }

    return std::sqrt(sum);
}

// Step 3: Calculate Mean of All Points Assigned to a Centroid.
void centroidsMean(int dims, int k)
{

    std::vector<std::vector<double>> sums(k, std::vector<double>(dims, 0.0));
    std::vector<int> counts(k, 0);

    // Sum each coordinate of points assigned to each cluster.
    int n = static_cast<int>(centroidAssigner.size());
    for (int pointIndex = 0; pointIndex < n; pointIndex++) {
        int cluster = centroidAssigner[pointIndex];

        counts[cluster]++;

        for (int d = 0; d < dims; d++) {
            sums[cluster][d] += points[pointIndex][d];
        }
    }

    // Convert coordinate sums into averages.
    for (int c = 0; c < k; c++) {
        if (counts[c] == 0) {
            continue; // Keep the previous center if no points assigned.
        }

        for (int d = 0; d < dims; d++) {
            centroids[c][d] = sums[c][d] / counts[c];
        }
    }
}

void kmeans(struct options_t* opts) {

    // Step 1: Initialize Centroids
    int num_points = static_cast<int>(points.size());
    randomCentroids(opts->num_cluster, num_points, opts->seed);

    // Book-Keeping
    int iterations = 0;
    bool done = false;

    auto start = std::chrono::high_resolution_clock::now();
    while(!done)
    {
        auto oldCentroids = centroids;
        iterations++;

        // Step 2: Map Each Point to it's Nearest Centroid.
        nearestCentroid(opts->num_cluster, num_points, opts->dims);

        // Step 3: Calculate Mean of All Points Assigned to a Centroid Then Move the Centroids Closer to their Destination.
        centroidsMean(opts->dims, opts->num_cluster);
        

        // how far did each centroid move?
        double maxMove = 0;
        for (int c = 0; c < opts->num_cluster; c++) {
            double move = euclideanDistance(oldCentroids[c], centroids[c], opts->dims);
            if (move > maxMove) maxMove = move;
        }

        // Step 4: Repeat Steps 2 and 3 Until the Centroids Stop Moving.
        if (maxMove < opts->threshold || iterations >= opts->max_num_iter)
            done = true;

    }
    auto end = std::chrono::high_resolution_clock::now();
    double ms = std::chrono::duration<double, std::milli>(end - start).count();
    printf("%d,%lf\n", iterations, ms / iterations);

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
  
}
