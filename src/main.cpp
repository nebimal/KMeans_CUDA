#include <iostream>
#include "argparse.hpp"
#include "io.hpp"
#include "kmeans.hpp"
#include "operators.hpp"

using namespace std;

std::vector<std::vector<double>> points;

int main(int argc, char **argv){

    struct options_t opts;
    get_opts(argc, argv, &opts);
    read_file(opts.input_filename, &points);

    kmeans(&opts);
}