#ifndef _ARGPARSE_HPP
#define _ARGPARSE_HPP

enum impl_t {
    IMPL_SEQ    = 0,   // --use_cpu    (default)
    IMPL_CUDA   = 1,   // --use_cuda
    IMPL_SHMEM  = 2,   // --use_shmem
    IMPL_THRUST = 3    // --use_thrust
};

struct options_t {
    int     num_cluster;
    int     dims;
    char   *input_filename;
    int     max_num_iter;
    double  threshold;
    bool    flag;
    int     seed;
    int     implementation;   // one of impl_t
};

void get_opts(int argc, char **argv, struct options_t *opts);
#endif
