NVCC = nvcc
SRCS = ./src/*.cpp ./src/*.cu
INC = ./src/

# GPU architecture: sm_60 or newer is needed for atomicAdd on double.
# Code built for sm_60 also runs on newer GPUs.
ARCH = -arch=sm_60

# CUDA 12.0 only supports g++ up to version 12. If g++-12 is installed
# (e.g. on your WSL setup), use it as the host compiler; otherwise use the default.
CCBIN := $(shell command -v g++-12 2>/dev/null)
HOST = $(if $(CCBIN),-ccbin $(CCBIN))

OPTS = -std=c++17 -O3 $(ARCH) $(HOST) -Xcompiler -Wall

EXEC = bin/kmeans

all: clean compile

compile:
	mkdir -p bin
	$(NVCC) $(SRCS) $(OPTS) -I$(INC) -o $(EXEC)

clean:
	rm -f $(EXEC)

.PHONY: all compile clean