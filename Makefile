CC ?= cc
CFLAGS ?= -shared -fPIC -O2 -Wall -Wextra
LDFLAGS ?= -ldl

SO := lib/block_input_dev.so

all: $(SO)

$(SO): lib/block_input_dev.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

clean:
	rm -f $(SO)

.PHONY: all clean