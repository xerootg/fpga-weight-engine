# SPDX-License-Identifier: GPL-3.0-only
# fwe-test: hardware test program for the engine (docs/m1-hw-integration.md section 8).
# Builds against a llama.cpp checkout built with CMake (x86, GGML_NATIVE=ON) for ggml's quantizers and the
# dispatched IQ4_XS x Q8_K dot product.
#   make [LLAMA=~/llama.cpp]
LLAMA ?= $(HOME)/llama.cpp
LIBDIR ?= $(LLAMA)/build/bin
BUILD ?= build
CXX ?= g++
CXXFLAGS ?= -O2 -std=c++17 -Wall -Wextra
CPPFLAGS += -I$(LLAMA)/ggml/include -I../refgen
LDLIBS += -L$(LIBDIR) -lggml-cpu -lggml-base -Wl,-rpath,$(LIBDIR)

SRCS := fwe_test.cpp ../refgen/refgen_core.cpp

$(BUILD)/fwe_test: $(SRCS) ../refgen/refgen_core.h | $(BUILD)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(SRCS) -o $@ $(LDLIBS)

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)

.PHONY: clean
