# SPDX-License-Identifier: GPL-3.0-only
# CPTC reference decoder/encoder (README.md).
#   make test        unit tests, then a quick, small-sample self-check at K = 2, 3, 4 (about a minute)
#   make selfcheck   the README self-check run (tens of minutes per K; SELFCHECK_ARGS to change)
BUILD ?= build
CC ?= cc
CFLAGS ?= -O3 -march=native
CFLAGS += -std=c11 -Wall -Wextra
LDLIBS += -lm
QUICK_ARGS ?= -t 64 -r 4 -d 0 -n 2 -e 512 -s 1
SELFCHECK_ARGS ?= -t 2048 -r 20 -d 10 -n 10 -e 16384 -s 3

LIB := cptc.c cptc_enc.c
HDR := cptc.h cptc_enc.h

all: $(BUILD)/test_cptc $(BUILD)/selfcheck

$(BUILD)/%: %.c $(LIB) $(HDR) | $(BUILD)
	$(CC) $(CFLAGS) $< $(LIB) -o $@ $(LDLIBS)

$(BUILD):
	mkdir -p $@

test: all
	$(BUILD)/test_cptc
	printf 'nan %.0s' $$(seq 64) > $(BUILD)/nan_table.txt; \
	$(BUILD)/selfcheck -K 4 -i $(BUILD)/nan_table.txt >/dev/null 2>&1; [ $$? -ne 0 ] || { echo "selfcheck accepted a NaN table"; exit 1; }; \
	for a in "-s 0" "-e 0" "-t 0" "-T 0" "-c 0" "-c nan" "-c inf" "-t 18014398509481985" "-e 18014398509481985"; do \
	  $(BUILD)/selfcheck -K 4 $$a >/dev/null 2>&1; [ $$? -eq 2 ] || { echo "selfcheck accepted $$a"; exit 1; }; \
	done; echo "selfcheck rejects zero counts, bad scales and non-finite tables: ok"
	for k in 2 3 4; do $(BUILD)/selfcheck -K $$k $(QUICK_ARGS) || exit 1; done

selfcheck: $(BUILD)/selfcheck
	for k in 2 3 4; do $(BUILD)/selfcheck -K $$k $(SELFCHECK_ARGS) || exit 1; done

clean:
	rm -rf $(BUILD)

.PHONY: all test selfcheck clean
