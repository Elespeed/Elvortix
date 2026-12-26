CXX = g++
CXXFLAGS ?= -O2 -Wall -Wextra -Wpedantic
GIT_SHA ?= $(shell git rev-parse HEAD 2>/dev/null || printf '%040d' 0)
HEX_DIR ?= ../../../rtl/gpu_pico/components/rasterizer

.PHONY: all test clean
all: gpu_ref_cpp

gpu_ref_cpp: main.cpp renderer.cpp renderer.hpp json.hpp
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -std=c++17 -DGPU_REF_GIT_SHA='"$(GIT_SHA)"' main.cpp renderer.cpp $(LDFLAGS) $(LDLIBS) -o $@

test_ref_cpp: test_ref_cpp.cpp renderer.cpp renderer.hpp json.hpp
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -std=c++17 test_ref_cpp.cpp renderer.cpp $(LDFLAGS) $(LDLIBS) -o $@

test: gpu_ref_cpp test_ref_cpp
	./test_ref_cpp "$(HEX_DIR)"

clean:
	$(RM) gpu_ref_cpp test_ref_cpp
