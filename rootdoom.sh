#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# ROOTDoom: Unified management script for macOS and Linux.
# Handles building, testing, running, and environment configuration across any ROOT installation.
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd -- "$PROJECT_DIR"

BUILD_DIR="${ROOTDOOM_BUILD_DIR:-$PROJECT_DIR/build}"
OS_NAME=$(uname -s)

# -----------------------------------------------------------------------------
# ROOT Detection and Runtime Configuration
# -----------------------------------------------------------------------------

setup_local_alias() {
    local prefix="$1"
    # If this is a local ROOT with relocated modules on Linux, ensure symlink exists
    if [[ -f "$prefix/.rootdoom-relocated-modules" ]]; then
        local module_alias
        IFS= read -r module_alias < "$prefix/.rootdoom-relocated-modules"
        if [[ "$module_alias" == /tmp/rd-????????-64004 ]]; then
            if [[ ! -e "$module_alias" && ! -L "$module_alias" ]]; then
                ln -s -- "$prefix" "$module_alias"
            fi
            if [[ ! -L "$module_alias" || "$(readlink -f -- "$module_alias")" != "$(readlink -f -- "$prefix")" ]]; then
                rm -f "$module_alias" 2>/dev/null || true
                ln -s -- "$prefix" "$module_alias"
            fi
        fi
    elif [[ -d "$prefix/lib" && "$OS_NAME" == "Linux" ]]; then
        # Check if PCMs need relocation (CERN prebuilt binary)
        if command -v python3 >/dev/null 2>&1; then
            if grep -qm 1 '/github/home/ROOT-CI/build' "$prefix"/lib/*.pcm 2>/dev/null; then
                relocate_pcms "$prefix"
            fi
        fi
    fi
}

relocate_pcms() {
    local prefix="$1"
    echo "Relocating CERN ROOT module paths in $prefix..."
    python3 - "$prefix" <<'PY'
import hashlib
from pathlib import Path
import sys

prefix = Path(sys.argv[1]).resolve()
old = b'/github/home/ROOT-CI/build'
alias = Path('/tmp/rd-' + hashlib.sha256(str(prefix).encode()).hexdigest()[:8] + '-64004')
if alias.is_symlink():
    if alias.resolve() != prefix:
        alias.unlink()
        alias.symlink_to(prefix, target_is_directory=True)
elif alias.exists():
    pass
else:
    alias.symlink_to(prefix, target_is_directory=True)

replacement = str(alias).encode()
if len(replacement) <= len(old):
    replacement += b'/' * (len(old) - len(replacement))
    backup = prefix / 'pcm-original'
    backup.mkdir(exist_ok=True)
    sources = sorted(backup.glob('*.pcm'))
    if not sources:
        sources = sorted((prefix / 'lib').glob('*.pcm'))
        for source in sources:
            (backup / source.name).write_bytes(source.read_bytes())
        sources = sorted(backup.glob('*.pcm'))

    changes = 0
    for source in sources:
        original = source.read_bytes()
        changes += original.count(old)
        relocated = original.replace(old, replacement)
        if len(original) == len(relocated):
            (prefix / 'lib' / source.name).write_bytes(relocated)
    (prefix / '.rootdoom-relocated-modules').write_text(str(alias) + '\n')
PY
}

probe_root() {
    local prefix="$1"
    local rc="$prefix/bin/root-config"
    local r="$prefix/bin/root"
    [[ -x "$rc" && -x "$r" ]] || return 1

    setup_local_alias "$prefix"

    # Runtime probe: check if root starts and exits cleanly without crashing
    ROOTSYS="$prefix" \
    PATH="$prefix/bin:$PATH" \
    LD_LIBRARY_PATH="$prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    DYLD_LIBRARY_PATH="$prefix/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" \
    "$r" -l -n -b -q -e '0;' >/dev/null 2>&1
}

find_root() {
    local candidates=()

    # 1. User explicit environment variable
    if [[ -n "${ROOTDOOM_ROOT_PREFIX:-}" ]]; then
        candidates+=("$ROOTDOOM_ROOT_PREFIX")
    fi

    # 2. Existing ROOTSYS
    if [[ -n "${ROOTSYS:-}" ]]; then
        candidates+=("$ROOTSYS")
    fi

    # 3. Project-local bundled ROOT
    if [[ -d "$PROJECT_DIR/.deps/root" ]]; then
        candidates+=("$PROJECT_DIR/.deps/root")
    fi

    # 4. PATH root-config
    if command -v root-config >/dev/null 2>&1; then
        local path_prefix
        path_prefix=$(root-config --prefix 2>/dev/null || true)
        if [[ -n "$path_prefix" ]]; then
            candidates+=("$path_prefix")
        fi
    fi

    # 5. macOS Homebrew ROOT
    if command -v brew >/dev/null 2>&1; then
        local brew_prefix
        brew_prefix=$(brew --prefix root 2>/dev/null || true)
        if [[ -n "$brew_prefix" ]]; then
            candidates+=("$brew_prefix")
        fi
    fi

    # 6. Active Conda/Mamba environment
    if [[ -n "${CONDA_PREFIX:-}" && -x "$CONDA_PREFIX/bin/root-config" ]]; then
        candidates+=("$CONDA_PREFIX")
    fi

    # 7. Standard system locations
    for dir in /opt/homebrew/opt/root /usr/local/opt/root /opt/root /usr/local/root /usr; do
        if [[ -x "$dir/bin/root-config" ]]; then
            candidates+=("$dir")
        fi
    done

    # Probe each candidate and return first working installation
    local tested=""
    for c in "${candidates[@]}"; do
        c=$(cd -- "$c" 2>/dev/null && pwd || echo "$c")
        if [[ ":$tested:" == *":$c:"* ]]; then
            continue
        fi
        tested="$tested:$c"
        if probe_root "$c"; then
            echo "$c"
            return 0
        fi
    done

    return 1
}

setup_environment() {
    local root_prefix
    if ! root_prefix=$(find_root); then
        printf 'Error: No working CERN ROOT installation found.\n' >&2
        printf 'Install ROOT 6 with GUI and OpenGL support, or set ROOTDOOM_ROOT_PREFIX.\n' >&2
        exit 1
    fi

    setup_local_alias "$root_prefix"

    export ROOTSYS="$root_prefix"
    export PATH="$root_prefix/bin:$PATH"
    export LD_LIBRARY_PATH="$root_prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    if [[ "$OS_NAME" == "Darwin" ]]; then
        export DYLD_LIBRARY_PATH="$root_prefix/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
    fi
    export CMAKE_PREFIX_PATH="$root_prefix${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"

    # Search for VDT math library and add to CMAKE_PREFIX_PATH
    for candidate in "$root_prefix" /usr /usr/local /home/linuxbrew/.linuxbrew/opt/vdt /opt/homebrew/opt/vdt; do
        if [[ -f "$candidate/include/vdt/vdtMath.h" ]]; then
            export CMAKE_PREFIX_PATH="$CMAKE_PREFIX_PATH:$candidate"
            break
        fi
    done
}

# -----------------------------------------------------------------------------
# IWAD Detection
# -----------------------------------------------------------------------------

find_iwad() {
    if [[ $# -ge 1 && -f "$1" ]]; then
        echo "$1"
        return 0
    fi
    if [[ -n "${ROOTDOOM_IWAD:-}" && -f "$ROOTDOOM_IWAD" ]]; then
        echo "$ROOTDOOM_IWAD"
        return 0
    fi
    if [[ -n "${IWAD:-}" && -f "$IWAD" ]]; then
        echo "$IWAD"
        return 0
    fi

    local candidates=(
        "$PROJECT_DIR/.deps/doom-shareware/doom1.wad"
        "$PROJECT_DIR/doom95/DOOM1.WAD"
        "$PROJECT_DIR/doom1.wad"
        "$PROJECT_DIR/DOOM1.WAD"
        "$PROJECT_DIR/doom.wad"
        "$PROJECT_DIR/DOOM.WAD"
        "$PROJECT_DIR/rootdoom-data/doom1.wad"
        "$PROJECT_DIR/rootdoom-data/DOOM1.WAD"
    )
    for w in "${candidates[@]}"; do
        if [[ -f "$w" ]]; then
            echo "$w"
            return 0
        fi
    done
    return 1
}

# -----------------------------------------------------------------------------
# Actions
# -----------------------------------------------------------------------------

do_build() {
    setup_environment

    # Invalidate stale cache if configured with a different ROOT
    if [[ -f "$BUILD_DIR/CMakeCache.txt" ]]; then
        local cached_root_dir
        cached_root_dir=$(grep "^ROOT_DIR:PATH=" "$BUILD_DIR/CMakeCache.txt" 2>/dev/null | cut -d= -f2 || true)
        if [[ -n "$cached_root_dir" && "$cached_root_dir" != "$ROOTSYS"* ]]; then
            echo "Stale CMake cache detected ($cached_root_dir vs $ROOTSYS). Cleaning $BUILD_DIR..."
            rm -rf "$BUILD_DIR"
        fi
    fi

    mkdir -p "$BUILD_DIR"
    if [[ ! -f "$BUILD_DIR/CMakeCache.txt" ]]; then
        echo "Configuring ROOTDoom with CMake (${BUILD_TYPE:-Release})..."
        cmake -S "$PROJECT_DIR" -B "$BUILD_DIR" \
            -DCMAKE_BUILD_TYPE="${BUILD_TYPE:-Release}" \
            -DROOTDOOM_BUILD_TESTS=ON \
            -DROOTDOOM_ENABLE_GUI_TESTS=ON \
            "$@"
    fi

    local parallel_jobs
    parallel_jobs="${CMAKE_BUILD_PARALLEL_LEVEL:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)}"
    echo "Compiling ROOTDoom ($parallel_jobs parallel jobs)..."
    cmake --build "$BUILD_DIR" --parallel "$parallel_jobs"
}

do_test() {
    setup_environment
    if [[ ! -f "$BUILD_DIR/rootdoom" ]]; then
        do_build
    fi
    echo "Running ROOTDoom test suite..."
    ctest --test-dir "$BUILD_DIR" --output-on-failure "$@"
}

do_play() {
    setup_environment
    if [[ ! -x "$BUILD_DIR/rootdoom" ]]; then
        if [[ -x "$PROJECT_DIR/build-local/rootdoom" && "$BUILD_DIR" == "$PROJECT_DIR/build" ]]; then
            BUILD_DIR="$PROJECT_DIR/build-local"
        else
            do_build
        fi
    fi

    local has_iwad=false
    for arg in "$@"; do
        if [[ "$arg" == "--iwad" || "$arg" == --iwad=* ]]; then
            has_iwad=true
            break
        fi
    done

    local args=("$@")
    if [[ "$has_iwad" == false ]]; then
        local iwad
        if iwad=$(find_iwad); then
            args=(--iwad "$iwad" "${args[@]}")
        else
            printf 'Error: No Doom IWAD found.\n' >&2
            printf 'Specify --iwad /path/to/doom1.wad or place doom1.wad in the project root.\n' >&2
            exit 1
        fi
    fi

    exec "$BUILD_DIR/rootdoom" "${args[@]}"
}

do_play_root() {
    setup_environment
    local ext="so"
    if [[ "$OS_NAME" == "Darwin" ]]; then
        ext="dylib"
    fi

    if [[ ! -f "$BUILD_DIR/librootdoom.$ext" ]]; then
        if [[ -f "$PROJECT_DIR/build-local/librootdoom.$ext" ]]; then
            BUILD_DIR="$PROJECT_DIR/build-local"
        else
            do_build
        fi
    fi

    local iwad=""
    if [[ $# -ge 1 && ! "$1" =~ ^- ]]; then
        iwad="$1"
        shift
    else
        iwad=$(find_iwad || true)
    fi

    if [[ -z "$iwad" || ! -f "$iwad" ]]; then
        printf 'Error: No Doom IWAD found.\n' >&2
        printf 'Usage: %s play-root /path/to/doom1.wad (or place doom1.wad in project root)\n' "$0" >&2
        exit 1
    fi

    export ROOTDOOM_LIBRARY="$BUILD_DIR/librootdoom.$ext"
    local escaped=${iwad//\\/\\\\}
    escaped=${escaped//\"/\\\"}
    escaped=${escaped//$'\n'/\\n}

    exec root -l "macros/doom.C(\"$escaped\")" "$@"
}

do_check() {
    setup_environment
    local failures=0
    local log_file
    log_file=$(mktemp "${TMPDIR:-/tmp}/rootdoom-environment.XXXXXX")

    with_timeout() {
        local seconds=$1
        shift
        if command -v timeout >/dev/null 2>&1; then
            timeout "$seconds" "$@"
        elif command -v gtimeout >/dev/null 2>&1; then
            gtimeout "$seconds" "$@"
        else
            "$@"
        fi
    }

    echo "=== ROOTDoom Environment Diagnostics ==="
    echo "Operating System: $OS_NAME ($(uname -m))"
    echo "ROOT executable:  $(command -v root)"
    echo "ROOT version:     $(root-config --version)"
    echo "ROOT prefix:      $(root-config --prefix)"

    if with_timeout 30 root -l -n -b -q -e \
        'if (gSystem->Load("libGui") < 0 || gSystem->Load("libASImage") < 0) { gSystem->Exit(1); } std::cout << "ROOT_STARTUP_OK" << std::endl; 0;' \
        >"$log_file" 2>&1; then
        if grep -qx 'ROOT_STARTUP_OK' "$log_file" &&
            ! grep -Eq 'fatal error:|(^| )error:|^Error in|^Failed to load module|^Module .* not found' "$log_file"; then
            echo "PASS: ROOT interpreter starts and loads native GUI/image libraries."
        else
            echo "FAIL: ROOT startup confirmation is missing or diagnostics contain errors:"
            cat "$log_file"
            failures=$((failures + 1))
        fi
    else
        echo "FAIL: ROOT runtime probe failed."
        head -n 20 "$log_file"
        failures=$((failures + 1))
    fi

    if [[ "$OS_NAME" == "Darwin" ]]; then
        if root-config --has-cocoa 2>/dev/null | grep -qx yes; then
            echo "PASS: ROOT uses native macOS Cocoa backend (no X11 needed)."
        else
            echo "FAIL: ROOT was built without Cocoa support; ROOTDoom requires Cocoa on macOS."
            failures=$((failures + 1))
        fi
    elif [[ -z "${DISPLAY:-}" ]]; then
        echo "FAIL: DISPLAY is unset; native ROOT needs an X11 display on Linux."
        failures=$((failures + 1))
    elif ! command -v xdpyinfo >/dev/null 2>&1; then
        echo "WARNING: xdpyinfo is unavailable to verify display :0; skipping X11 display probe."
    elif with_timeout 10 xdpyinfo >"$log_file" 2>&1; then
        echo "PASS: X11 display $DISPLAY is accessible."
    else
        echo "FAIL: Cannot access X11 display $DISPLAY from this session."
        cat "$log_file"
        failures=$((failures + 1))
    fi

    local iwad
    if iwad=$(find_iwad); then
        echo "PASS: Doom IWAD found at $iwad"
    else
        echo "INFO: No Doom IWAD found in default paths. Supply doom1.wad to play."
    fi

    rm -f -- "$log_file"

    if [[ $failures -gt 0 ]]; then
        echo "Result: $failures environment check(s) failed."
        return 1
    else
        echo "Result: All required environment checks passed."
        return 0
    fi
}

do_clean() {
    echo "Cleaning build artifacts in $BUILD_DIR..."
    rm -rf "$BUILD_DIR"
    echo "Clean complete."
}

do_distclean() {
    echo "Cleaning all build directories, caches, and session data..."
    rm -rf "$PROJECT_DIR/build" "$PROJECT_DIR/build-local" "$PROJECT_DIR/build-debug" "$PROJECT_DIR/build-tsan"
    rm -rf "$PROJECT_DIR/rootdoom-data"
    rm -f "$PROJECT_DIR"/*.png "$PROJECT_DIR"/*.json "$PROJECT_DIR"/*.root
    echo "Distclean complete."
}

do_exec() {
    setup_environment
    if [[ $# -eq 0 ]]; then
        printf 'Usage: %s exec COMMAND [ARGUMENTS...]\n' "$0" >&2
        exit 2
    fi
    exec "$@"
}

show_help() {
    cat <<EOF
ROOTDoom: Doom inside a native CERN ROOT canvas

Usage: ./rootdoom.sh [COMMAND] [OPTIONS]

Commands:
  build             Configure and compile ROOTDoom
  test              Run the test suite via CTest (builds first if needed)
  play, run         Launch ROOTDoom with 3D OpenGL geometry renderer
  play-root         Launch ROOTDoom inside an interactive ROOT prompt
  check             Run system, ROOT, and display environment diagnostics
  clean             Remove the build directory
  distclean         Remove all build directories, caches, and save files
  exec, env         Execute any command within the resolved ROOT environment
  help              Show this help message

Options for play / run:
  --renderer MODE   rootgl (default 3D OpenGL viewer) or classic (software framebuffer)
  --wireframe       Render 3D world as triangle wireframe
  --batch-game      Run headless smoke test without opening a display
  --iwad PATH       Explicit path to doom1.wad or DOOM.WAD
  --duration SECS   Stop automatically after N seconds
  --screenshot PNG  Save final canvas image on exit
  --metrics JSON    Save FPS, timing, CPU and memory metrics on exit

Environment variables:
  ROOTDOOM_ROOT_PREFIX  Explicit ROOT installation path
  ROOTDOOM_IWAD         Path to Doom IWAD
  ROOTDOOM_BUILD_DIR    Custom build directory (default: ./build)
  BUILD_TYPE            CMake build type (default: Release)
EOF
}

# -----------------------------------------------------------------------------
# Entry Point
# -----------------------------------------------------------------------------

command="${1:-help}"
if [[ $# -gt 0 ]]; then shift; fi

case "$command" in
    build)
        do_build "$@"
        ;;
    test|check-test)
        do_test "$@"
        ;;
    play|run)
        do_play "$@"
        ;;
    play-root|run-root|macro)
        do_play_root "$@"
        ;;
    check|check-env)
        do_check "$@"
        ;;
    clean)
        do_clean
        ;;
    distclean)
        do_distclean
        ;;
    prepare|prepare-local-root)
        setup_environment
        echo "ROOT environment prepared: $ROOTSYS"
        ;;
    exec|env)
        do_exec "$@"
        ;;
    help|--help|-h)
        show_help
        ;;
    *)
        printf 'Unknown command: %s\n\n' "$command" >&2
        show_help >&2
        exit 1
        ;;
esac
