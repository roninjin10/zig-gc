#!/bin/sh
# Measure the garbage collector against programs that manage their memory explicitly.
#
#   sh test/gc/bench/run.sh [options] <zig> <lib-dir> [benchmark...]
#
#   -m "MODES"  how to compile, see ../compile.sh (default: "c-fast"; "native" is unoptimised code)
#   -r N        timed runs of every program (default: 5), after one that is not counted
#   -g "FLAGS"  what the garbage-collected variant is compiled with (default: -fgc)
#   -w DIR      working directory; a new or empty one (default: a new directory in $TMPDIR)
#
# Environment: CC (clang, else cc), PIN (a CPU number for taskset; default: not pinned), GC_TEST_VMEM
# (address space limit in KiB, 4194304: a collector that leaks must not take the machine down).
#
# For every benchmark and variant it prints the median wall time of the work itself, its spread (minimum
# and maximum), the largest resident set of any run, and the counters of std.gc of the last run. A program
# checks its own result; one that is wrong, crashes or does not compile is reported and makes the exit
# status 1. Every raw line is kept in <DIR>/raw.txt.
#
# `gc` is the garbage-collected program and `manual` its twin with std.heap.smp_allocator. `compute`
# allocates nothing and is the same file compiled with and without -fgc.

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2; exit 2; }

modes=c-fast runs=5 gc_flags=-fgc work=
while getopts m:r:g:w:h option; do
    case $option in
        m) modes=$OPTARG ;;
        r) runs=$OPTARG ;;
        g) gc_flags=$OPTARG ;;
        w) work=$OPTARG ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -ge 2 ] || usage
zig=$1 lib=$2
shift 2
here=$(cd "$(dirname "$0")" && pwd) || exit 2
. "$here/../compile.sh"
[ $# -gt 0 ] || set -- compute binary_trees list_churn map_strings

pin=
[ -z "$PIN" ] || pin="taskset -c $PIN"
failed=0

# measure <mode> <benchmark> <variant> <source> [flags]
measure() {
    mode=$1 name=$2 variant=$3 source=$here/$4
    dir=$work/$1-$2-$3
    mkdir "$dir"
    exe=$dir/$name
    mode_options "$mode" "$exe"
    if ! { $build_timeout "$zig" build-exe -target $target --name "$name" -femit-bin="$image" $options $5 -Mroot="$source" &&
        { ! uses_c "$mode" || link_c "$exe" "$image"; }; } >"$dir/build.log" 2>&1; then
        printf '%-7s %-13s %-7s does not compile, see %s\n' "$mode" "$name" "$variant" "$dir/build.log"
        failed=1
        return
    fi
    i=0
    while [ $i -le "$runs" ]; do
        line=$( (ulimit -c 0; ulimit -v "${GC_TEST_VMEM:-4194304}"; exec $pin timeout -k 5 300 "$exe") 2>&1)
        status=$?
        if [ $status != 0 ]; then
            printf '%-7s %-13s %-7s failed with status %s: %s\n' "$mode" "$name" "$variant" $status "$line" | head -c 300
            echo
            failed=1
            return
        fi
        # The first run only warms the page cache.
        [ $i = 0 ] || echo "mode=$mode bench=$name variant=$variant run=$i $line" | tee -a "$work/raw.txt" >>"$dir/runs"
        i=$((i + 1))
    done
    tr ' ' '\n' <"$dir/runs" | sed -n 's/^us=//p' | sort -n | awk -v runs="$runs" -v id="$mode $name $variant" \
        -v memory="$(tr ' ' '\n' <"$dir/runs" | sed -n 's/^maxrss_kib=//p' | sort -n | tail -n 1)" \
        -v counters="$(tail -n 1 "$dir/runs" | tr ' ' '\n' | grep -v '^\(mode\|bench\|variant\|run\|us\|maxrss_kib\)=' | tr '\n' ' ')" '
        { t[NR] = $1 / 1000 }
        END {
            split(id, w, " ")
            median = NR % 2 ? t[(NR + 1) / 2] : (t[NR / 2] + t[NR / 2 + 1]) / 2
            printf "%-7s %-13s %-7s %9.1f ms  (%.1f .. %.1f, n=%d) %8.1f MiB  %s\n", w[1], w[2], w[3], median, t[1], t[NR], NR, memory / 1024, counters
        }'
}

describe
echo "machine:  $(uname -srm), $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -n 1), load $(cut -d' ' -f1 /proc/loadavg)"
printf '%-7s %-13s %-7s %12s  %s\n' mode benchmark variant median "(min .. max, runs)  max RSS  std.gc counters"
for mode in $modes; do
    for name in "$@"; do
        if [ -f "$here/$name.zig" ]; then
            measure "$mode" "$name" gc "$name.zig" "$gc_flags"
            measure "$mode" "$name" manual "$name.zig"
        else
            measure "$mode" "$name" gc "${name}_gc.zig" "$gc_flags"
            measure "$mode" "$name" manual "${name}_manual.zig"
        fi
    done
done
exit $failed
