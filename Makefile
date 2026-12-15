PREFIX ?= $(HOME)/.local
LIBDIR ?= $(PREFIX)/lib/alchemsh
BINDIR ?= $(PREFIX)/bin
SKILLDIR ?= $(HOME)/.claude/skills/alchemsh
CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all build helper escript test pty-test install uninstall install-skill uninstall-skill clean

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

# Claude Code skill that teaches agents how to use alchemsh. References are
# copied (symlinks dereferenced) so the installed skill is self-contained.
install-skill:
	rm -f "$(SKILLDIR)/SKILL.md" "$(SKILLDIR)"/references/*.md
	mkdir -p "$(SKILLDIR)/references"
	cp skills/alchemsh/SKILL.md "$(SKILLDIR)/SKILL.md"
	cp -L skills/alchemsh/references/*.md "$(SKILLDIR)/references/"
	@echo "installed Claude Code skill -> $(SKILLDIR)"

uninstall-skill:
	rm -f "$(SKILLDIR)/SKILL.md" "$(SKILLDIR)"/references/*.md
	-rmdir "$(SKILLDIR)/references" "$(SKILLDIR)" 2>/dev/null

uninstall:
	rm -f "$(BINDIR)/alchemsh"
	rm -rf "$(LIBDIR)"

clean:
	rm -f priv/alchemsh.escript priv/alchemsh_exec
	rm -rf _build
