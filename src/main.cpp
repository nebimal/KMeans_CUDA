#include <iostream>
#include "argparse.hpp"
#include "io.hpp"
#include "kmeans.hpp"
#include "operators.hpp"

using namespace std;

vector<std::vector<double>> points;

int main(int argc, char **argv){

    struct options_t opts;
    get_opts(argc, argv, &opts);
    read_file(opts.input_filename, &points);

    // Pick which implementation to run (set by --use_cpu / --use_cuda / ...)
    switch (opts.implementation) {
    case IMPL_CUDA:
        kmeans_cuda(&opts);     // basic CUDA version (kmeans_kernel.cu)
        break;
    case IMPL_SHMEM:
        kmeans_cuda(&opts);     // shared-memory version (kmeans_kernel.cu)
        break;
    case IMPL_THRUST:
        cerr << "This implementation is not written yet." << std::endl;
        return 1;
    case IMPL_SEQ:
    default:
        kmeans(&opts);          // sequential CPU version (kmeans.cpp)
        break;
    }
    return 0;
}