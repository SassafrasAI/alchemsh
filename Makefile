PREFIX ?= $(HOME)/.local
LIBDIR ?= $(PREFIX)/lib/alchemsh
BINDIR ?= $(PREFIX)/bin
CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all build helper escript test pty-test install uninstall clean

all: build

build: helper escript

helper: priv/alchemsh_exec

priv/alchemsh_exec: c_src/alchemsh_exec.c
	mkdir -p priv
	$(CC) $(CFLAGS) -o priv/alchemsh_exec c_src/alchemsh_exec.c

escript:
	MIX_ENV=prod mix escript.build

test: helper
	mix test --warnings-as-errors

pty-test: build
	python3 test/pty_smoke.py

install: build
	mkdir -p "$(LIBDIR)/priv" "$(LIBDIR)/bin" "$(BINDIR)"
	# Remove before copying: overwriting a signed Mach-O in place makes macOS
	# kill it with SIGKILL (stale code-signature cache on the old inode).
	rm -f "$(LIBDIR)/priv/alchemsh.escript" "$(LIBDIR)/priv/alchemsh_exec" "$(LIBDIR)/bin/alchemsh"
	cp priv/alchemsh.escript "$(LIBDIR)/priv/alchemsh.escript"
	cp priv/alchemsh_exec "$(LIBDIR)/priv/alchemsh_exec"
	cp bin/alchemsh "$(LIBDIR)/bin/alchemsh"
	chmod +x "$(LIBDIR)/priv/alchemsh.escript" "$(LIBDIR)/priv/alchemsh_exec" "$(LIBDIR)/bin/alchemsh"
	ln -sf "$(LIBDIR)/bin/alchemsh" "$(BINDIR)/alchemsh"

uninstall:
	rm -f "$(BINDIR)/alchemsh"
	rm -rf "$(LIBDIR)"

clean:
	rm -f priv/alchemsh.escript priv/alchemsh_exec
	rm -rf _build
