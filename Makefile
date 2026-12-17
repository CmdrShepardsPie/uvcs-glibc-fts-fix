ifeq ($(origin CC),default)
CC := gcc
endif
OUT ?= libuvcs_fts_fix.so
CFLAGS := -shared -fPIC -O2 -Wall -Wextra -Werror -Wpedantic -pthread
LDFLAGS := -ldl -pthread

.PHONY: all test clean

all: $(OUT)

$(OUT): libuvcs_fts_fix.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

test: all
	bash tests/run_tests.sh

clean:
	rm -f libuvcs_fts_fix.so
