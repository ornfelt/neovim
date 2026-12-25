#!/usr/bin/env bash
# Builds and starts my nvim fork from this checkout without touching the nvim that is
# installed under /usr/local or /usr. Both read the same config.
#
# It is built in .deps and build, as `make` does it, and not installed: `nvimswitch fork`
# and `vim` in ~/.zshrc (NVIM_USE_FORK=1) start build/bin/nvim from there.
# On Windows: run-custom-nvim.ps1
#
# Usage examples:
#
# start the built fork, with or without files:
# ./run-custom-nvim.sh
# ./run-custom-nvim.sh notes.txt src/main.c
#
# build, then start it:
# ./run-custom-nvim.sh --build
#
# build only:
# ./run-custom-nvim.sh --build --no-run
#
# build a checkout in another directory (positional or named):
# ./run-custom-nvim.sh ~/src/neovim --build
# ./run-custom-nvim.sh --path ~/src/neovim --build
#
# build the dependencies again, although they are there:
# ./run-custom-nvim.sh --build --deps --no-run
#
# pass options on to nvim (after --):
# ./run-custom-nvim.sh -- --clean notes.txt
#
# print the equivalent commands instead of running anything:
# ./run-custom-nvim.sh --build --show-cmd
#
# print this help and exit (help / -h / --help, any casing):
# ./run-custom-nvim.sh help
# ./run-custom-nvim.sh --help

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename -- "${BASH_SOURCE[0]}")"

REPO_PATH=""    # checkout to build / run; default: this script's dir
BUILD=0         # build the dependencies (when needed) and nvim first
DEPS=0          # build the dependencies even when they are up to date
NO_RUN=0        # build only; don't start nvim afterwards
SHOW_CMD=0      # print the commands this run would execute instead
NVIM_ARGS=()    # files, and what follows --

BUILD_TYPE=Release
DEPS_LIST=cmake.deps/deps.txt
# Only a checkout with the fast start has it (master and fast-start; not upstream's branches)
FAST_START_FILE=runtime/lua/vim/_core/loader_bundle.lua
ZIG_VERSION=0.17

color_ok()       { printf '\033[0;32m%s\033[0m\n' "$*"; }
color_err()      { printf '\033[0;31m%s\033[0m\n' "$*" >&2; }
color_warn()     { printf '\033[0;33m%s\033[0m\n' "$*"; }
color_info()     { printf '\033[0;36m%s\033[0m\n' "$*"; }
color_info_alt() { printf '\033[0;35m%s\033[0m\n' "$*"; }

usage() {
    color_info_alt "$SCRIPT_NAME - build and start my nvim fork"
    cat <<'USAGE'

The fork is built in this checkout; the installed nvim is left alone. Both read the
same config. `nvimswitch fork` makes a plain `nvim` start this build.
USAGE
    echo
    color_info 'Usage:'
    printf '  ./%s [path] [options] [<file> ...] [-- <nvim args>]\n\n' "$SCRIPT_NAME"
    color_info 'Options:'
    printf '  path, --path <dir>    neovim checkout to build / run; also accepted as the first argument\n'
    printf '                        (default: %s)\n' "$SCRIPT_DIR"
    cat <<'USAGE'
  --build               build the dependencies (when needed) and nvim
  --deps                with --build: build the dependencies again
  --no-run              build only; do not start nvim afterwards
  --show-cmd            print the equivalent commands instead of running them
  -h, --help, help      show this help
USAGE
    echo
    color_info 'Examples:'
    printf '  ./%s notes.txt               start the built fork\n' "$SCRIPT_NAME"
    printf '  ./%s --build                 build, then start\n' "$SCRIPT_NAME"
    printf '  ./%s --build --no-run        build only\n' "$SCRIPT_NAME"
    printf '  ./%s ~/src/neovim --build    another checkout\n' "$SCRIPT_NAME"
    printf '  ./%s -- --clean notes.txt    options for nvim\n' "$SCRIPT_NAME"
    printf '  ./%s --build --show-cmd      print, do not execute\n' "$SCRIPT_NAME"
    echo
    color_warn 'Notes:'
    cat <<USAGE
  Options are matched case-insensitively.
  The first build downloads the dependencies. It needs cmake, a C compiler, gettext and
  zig $ZIG_VERSION (for libghostty); ninja is used when it is there.
  NVIM_USE_FORK=1 makes vim in ~/.zshrc start this build. NVIM_FAST_START only controls the
  fork's faster start, which is meant for Windows. ~/.xinitrc sets both.
  An nvim that is running keeps the old build until it is restarted.
USAGE
}

is_checkout() { [ -f "$1/$DEPS_LIST" ]; }

need_value() {
    [ $# -ge 2 ] && return
    color_err "$1 needs a value"
    exit 1
}

# options are matched case-insensitively, like the ps1 version
while [ $# -gt 0 ]; do
    arg="$1"
    case "$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')" in
        --path)     need_value "$@"; REPO_PATH="$2"; shift 2 ;;
        --build)    BUILD=1; shift ;;
        --deps)     DEPS=1; shift ;;
        --no-run)   NO_RUN=1; shift ;;
        --show-cmd) SHOW_CMD=1; shift ;;
        -h|--help|help|/h|/help|'/?'|'-?')  usage; exit 0 ;;
        --)         shift; NVIM_ARGS+=("$@"); break ;;
        -*)         color_err "Unknown option: $arg (nvim's own go after --)"; exit 1 ;;
        *)          if [ -z "$REPO_PATH" ] && [ ${#NVIM_ARGS[@]} -eq 0 ] && is_checkout "$arg"; then
                        REPO_PATH="$arg"
                    else
                        NVIM_ARGS+=("$arg")
                    fi
                    shift ;;
    esac
done

REPO_PATH="${REPO_PATH:-$SCRIPT_DIR}"
is_checkout "$REPO_PATH" || {
    color_err "Not a neovim checkout: $REPO_PATH"
    exit 1
}
REPO_PATH="$(cd -- "$REPO_PATH" && pwd)"
JOBS="$(nproc 2>/dev/null || echo 4)"

DEPS_DIR="$REPO_PATH/.deps"
BUILD_DIR="$REPO_PATH/build"
EXE_PATH="$BUILD_DIR/bin/nvim"
# Written after a complete build of the dependencies: the hash of deps.txt they were built from
DEPS_STAMP="$DEPS_DIR/built-from.sha256"

deps_hash() { sha256sum "$REPO_PATH/$DEPS_LIST" | cut -d' ' -f1; }

deps_needed() {
    [ "$DEPS" -eq 1 ] || [ ! -f "$DEPS_STAMP" ] || [ "$(cat "$DEPS_STAMP")" != "$(deps_hash)" ]
}

# An existing tree keeps its generator: cmake refuses to change it
generator_args() {
    [ -f "$1/CMakeCache.txt" ] || ! command -v ninja >/dev/null || printf '%s\n' -G Ninja
}

mapfile -t deps_generator < <(generator_args "$DEPS_DIR")
mapfile -t nvim_generator < <(generator_args "$BUILD_DIR")
deps_configure=(cmake -S "$REPO_PATH/cmake.deps" -B "$DEPS_DIR" "${deps_generator[@]}" -D CMAKE_BUILD_TYPE="$BUILD_TYPE")
deps_build=(cmake --build "$DEPS_DIR" --parallel "$JOBS")
[ "$DEPS" -eq 1 ] && deps_build+=(--clean-first)
nvim_configure=(cmake -S "$REPO_PATH" -B "$BUILD_DIR" "${nvim_generator[@]}" -D CMAKE_BUILD_TYPE="$BUILD_TYPE")
nvim_build=(cmake --build "$BUILD_DIR" --parallel "$JOBS")

show() { printf '%q ' "$@" | sed 's/ $//'; echo; }

if [ "$SHOW_CMD" -eq 1 ]; then
    origin="# equivalent of: ./$SCRIPT_NAME"
    [ "$REPO_PATH" != "$SCRIPT_DIR" ] && origin+=" --path $(printf '%q' "$REPO_PATH")"
    [ "$BUILD" -eq 1 ] && origin+=" --build"
    [ "$DEPS" -eq 1 ] && origin+=" --deps"
    [ "$NO_RUN" -eq 1 ] && origin+=" --no-run"
    color_info_alt "$origin"
    if [ "$BUILD" -eq 1 ]; then
        if deps_needed; then
            show "${deps_configure[@]}"
            show "${deps_build[@]}"
            printf 'sha256sum %q | cut -d" " -f1 > %q\n' "$REPO_PATH/$DEPS_LIST" "$DEPS_STAMP"
        else
            echo '# the dependencies are up to date'
        fi
        show "${nvim_configure[@]}"
        show "${nvim_build[@]}"
    fi
    [ "$NO_RUN" -eq 0 ] && show env VIMRUNTIME="$REPO_PATH/runtime" "$EXE_PATH" "${NVIM_ARGS[@]}"
    exit 0
fi

run_step() {
    local what="$1" status
    shift
    color_info "$what ..."
    "$@"
    status=$?
    [ "$status" -eq 0 ] && return
    color_err "$what failed (exit code $status)"
    exit "$status"
}

if [ "$BUILD" -eq 1 ]; then
    if [ ! -f "$REPO_PATH/$FAST_START_FILE" ]; then
        color_warn "This checkout ($(git -C "$REPO_PATH" branch --show-current 2>/dev/null)) has no fast start; the fork's master has it."
    fi
    command -v cmake >/dev/null || { color_err 'cmake was not found on PATH.'; exit 1; }
    if deps_needed; then
        # libghostty is built with zig; without this check that fails after minutes
        if grep -q '^GHOSTTY_URL' "$REPO_PATH/$DEPS_LIST" && ! command -v zig >/dev/null; then
            color_err "zig was not found on PATH; the dependency libghostty needs zig $ZIG_VERSION.x."
            color_warn 'Get it from https://ziglang.org/download/ (Debian has no package) and put its dir on PATH.'
            exit 1
        fi
        rm -f "$DEPS_STAMP"
        run_step 'Configuring the dependencies' "${deps_configure[@]}"
        run_step 'Building the dependencies' "${deps_build[@]}"
        deps_hash > "$DEPS_STAMP"
    else
        color_info 'The dependencies are up to date.'
    fi
    run_step 'Configuring nvim' "${nvim_configure[@]}"
    run_step 'Building nvim' "${nvim_build[@]}"
    color_ok "Built: $("$EXE_PATH" --version | head -n 1) ($EXE_PATH)"
fi
[ "$NO_RUN" -eq 1 ] && exit 0

if [ ! -x "$EXE_PATH" ]; then
    color_err "Not built yet: $EXE_PATH"
    color_warn 'Run this script with --build.'
    exit 1
fi
# The build has /usr/local compiled in: without this it loads the installed nvim's runtime
export VIMRUNTIME="$REPO_PATH/runtime"
exec "$EXE_PATH" "${NVIM_ARGS[@]}"
