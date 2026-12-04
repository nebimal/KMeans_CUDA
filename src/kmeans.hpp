#ifndef _KMEANS_HPP
#define _KMEANS_HPP
#include <vector>

int kmeans_rand();
void kmeans_srand(unsigned int seed);
void randomCentroids(int k, int num_points, int seed);
void nearestCentroid(int k, int num_points, int dim);
double euclideanDistance(std::vector<double>& point, std::vector<double>& centroid, int dim);
void centroidsMean(int dims, int k);
void kmeans(struct options_t* opts);
void kmeans_cuda(struct options_t* opts);           // defined in kmeans_kernel.cu
void kmeans_thrust(struct options_t* opts);         // defined in kmeans_thrust.cu

extern std::vector<std::vector<double>> centroids;   
extern std::vector<int> centroidAssigner;           

#endif
