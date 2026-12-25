# Sourced by run.sh and bench/run.sh, with $zig, $lib, $modes and $work set by them.
#
# Modes:
#   native   self-hosted x86_64 backend, -Odebug, no libc
#   pie      the same as a position-independent executable
#   c-debug, c-safe, c-fast, c-small
#            C backend with that optimisation mode, then $CC -O2, linked with libc. The compiler can be
#            built without LLVM, so this is the way to optimised code, and optimised code is where missing
#            stack and register roots show.

CC=${CC:-$(command -v clang || echo cc)}
target=x86_64-linux
build_timeout="timeout -k 5 600"

usage_error() { echo "$(basename "$0"): $*" >&2; exit 2; }

case $zig in */*) zig=$(cd "$(dirname "$zig")" && pwd)/$(basename "$zig") ;; esac
command -v "$zig" >/dev/null || usage_error "no such compiler: $zig"
[ -f "$lib/std/std.zig" ] || usage_error "not a zig lib directory: $lib"
lib=$(cd "$lib" && pwd)
for mode in $modes; do
    case $mode in
        native | pie | c-debug | c-safe | c-fast | c-small) ;;
        *) usage_error "unknown mode: $mode" ;;
    esac
done
if [ -n "$work" ]; then
    mkdir -p "$work" && [ -z "$(ls -A "$work")" ] || usage_error "the working directory must be new or empty"
else
    work=$(mktemp -d "${TMPDIR:-/tmp}/zig-gc-test.XXXXXX") || exit 2
fi
work=$(cd "$work" && pwd)
export ZIG_LIB_DIR="$lib"
# Always new caches: cached ZIR is found by source text and version string, so a changed compiler with an
# unchanged version would be tested with the ZIR of the one before.
export ZIG_LOCAL_CACHE_DIR="$work/cache" ZIG_GLOBAL_CACHE_DIR="$work/gcache"

describe() {
    echo "compiler: $zig ($("$zig" version 2>/dev/null || echo 'version unknown'))"
    echo "lib:      $lib"
    echo "results:  $work"
}

uses_c() { case $1 in c-*) ;; *) return 1 ;; esac; }

# mode_options <mode> <exe>: sets $options for the compiler, and $image to the file it has to emit.
mode_options() {
    case $1 in
        native) options=-Odebug image=$2 ;;
        pie) options="-Odebug -fPIE" image=$2 ;;
        c-*) options="-O${1#c-} -ofmt=c -lc -fstrip" image=$2.c ;;
    esac
}

# link_c <exe> <c-file>...: the same steps as in bootstrap.c.
link_c() {
    out=$1
    shift
    if [ ! -f "$work/compiler_rt.o" ]; then
        $build_timeout "$zig" build-obj -ofmt=c -lc -Ofast -fstrip -target $target --name compiler_rt \
            -femit-bin="$work/compiler_rt.c" -Mroot="$lib/compiler_rt.zig" &&
            $build_timeout "$CC" -c -O2 -w -std=c99 -fno-builtin -fno-strict-aliasing -I"$lib" \
                -o "$work/compiler_rt.o" "$work/compiler_rt.c" || return 1
    fi
    $build_timeout "$CC" -O2 -w -std=c99 -fno-strict-aliasing -fno-stack-protector -I"$lib" \
        -o "$out" "$@" "$work/compiler_rt.o" -pthread -lm
}
