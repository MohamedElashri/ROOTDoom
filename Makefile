# SPDX-License-Identifier: GPL-2.0-or-later
# ROOTDoom Makefile
# Unified build and execution for macOS and Linux across any ROOT installation.

SHELL := /usr/bin/env bash
SCRIPT := ./rootdoom.sh

.DEFAULT_GOAL := all

.PHONY: all build test check run play run-root play-root check-env clean distclean help

all: build

build:
	@$(SCRIPT) build

test: check
check:
	@$(SCRIPT) test

run: play
play:
	@$(SCRIPT) play $(if $(IWAD),--iwad $(IWAD)) $(if $(RENDERER),--renderer $(RENDERER)) $(ARGS)

run-root: play-root
play-root:
	@$(SCRIPT) play-root $(IWAD)

check-env:
	@$(SCRIPT) check

clean:
	@$(SCRIPT) clean

distclean:
	@$(SCRIPT) distclean

help:
	@echo "ROOTDoom Build & Run Targets:"
	@echo "  make              - Configure and compile ROOTDoom (default)"
	@echo "  make build        - Compile ROOTDoom"
	@echo "  make test         - Run test suite via CTest"
	@echo "  make run          - Launch ROOTDoom (alias: make play)"
	@echo "  make run-root     - Launch Doom inside an interactive ROOT session"
	@echo "  make check-env    - Run ROOT & display diagnostics"
	@echo "  make clean        - Remove build artifacts"
	@echo "  make distclean    - Remove all builds, caches, and save files"
	@echo ""
	@echo "Variables (optional):"
	@echo "  make run IWAD=/path/to/doom1.wad"
	@echo "  make run RENDERER=classic   (or rootgl)"
	@echo "  make run ARGS=\"--wireframe --duration 10\""
