#!/bin/sh
# Run the garbage collector tests with a given compiler, without the build system.
#
#   sh test/gc/run.sh [options] <zig> <lib-dir> [test...]
#
#   -m "MODES"  how to build and run every test (default: "native c-safe c-fast"):
#                 native, pie, c-debug, c-safe, c-fast, c-small; see compile.sh
#   -g "FLAGS"  what `flags=-fgc` tests are compiled with (default: -fgc). Give an empty string for a
#               compiler that does not know the option: programs that only use the `std.gc` API run
#               without it, everything that needs the compiler's part then fails, as it must.
#   -f STRING   only tests whose name contains STRING; may be given several times
#   -w DIR      working directory; a new or empty one (default: a new directory in $TMPDIR)
#   -v          show the output of every program, not only of failed ones
#
# Environment: CC (clang, else cc), GC_TEST_VMEM (address space limit in KiB, 4194304). No compilation may
# take longer than 10 minutes.
#
# A test is any .zig file next to this script with a line `// gc-test: key=value...`:
#   needs=nothing|lowering|heap|roots   parts of the implementation it depends on (informative)
#   flags=none                          compile without -fgc
#   kind=test                           use `zig test` instead of `zig build-exe`
#   dep=FILE                            also a module FILE, compiled with -fno-gc
#   csrc=FILE                           also a C file, compiled by $CC
#   timeout=SECONDS                     (default 60)
#   expect=panic:MESSAGE                dies by a panic with this message (`_` stands for a space)
#   expect=compile-error:MESSAGE        does not compile, for this reason
#   expect=no-gc-symbols                runs, and contains nothing of std.gc
# By default a test must compile, run and exit with status 0.
#
# Exit status: 0 if every requested test passed in every mode, 1 if one failed or did not compile,
# 2 for wrong usage, 3 if nothing failed but something was skipped.

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2; exit 2; }

modes="native c-safe c-fast" gc_flags="-fgc" work="" verbose=0 filters=""
while getopts m:g:f:w:vh option; do
    case $option in
        m) modes=$OPTARG ;;
        g) gc_flags=$OPTARG ;;
        f) filters="$filters $OPTARG" ;;
        w) work=$OPTARG ;;
        v) verbose=1 ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -ge 2 ] || usage
zig=$1 lib=$2
shift 2
vmem=${GC_TEST_VMEM:-4194304}

here=$(cd "$(dirname "$0")" && pwd) || exit 2
. "$here/compile.sh"

if [ $# -eq 0 ]; then
    set -- $(cd "$here" && grep -l '^// gc-test:' ./*.zig | sed 's,^\./,,; s,\.zig$,,' |
        { [ -z "$filters" ] && cat || grep $(printf ' -F -e %s' $filters); })
    [ $# -gt 0 ] || usage_error "no test matches:$filters"
fi

symbols='gc[._]\(Heap\|roots\|layout\|escape\)'
passed=0 failed=0 broken=0 skipped=0 failures=""

# The value of a key in the `// gc-test:` line of the current test.
directive() {
    printf '%s\n' "$directives" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

# build <mode> <test>: leaves $exe, and in $image the file whose symbols can be searched.
build() {
    mode=$1 test=$2 dir=$work/$1/$2
    exe=$dir/$test
    mode_options "$mode" "$exe"
    if [ "$(directive kind)" = test ]; then command="test --test-no-exec"; else command=build-exe; fi
    if [ "$(directive flags)" = none ]; then flags=; else flags=$gc_flags; fi
    dep=$(directive dep) csrc=$(directive csrc) object=
    if [ -n "$csrc" ] && ! uses_c "$mode"; then
        object=$dir/$csrc.o
        "$CC" -O2 -fno-stack-protector -c "$here/$csrc" -o "$object" || return 1
    fi
    set -- "$zig" $command -target $target --name "$test" -femit-bin="$image" $object $options $flags
    if [ -n "$dep" ]; then
        [ -z "$flags" ] || flags=-fno-gc
        set -- "$@" --dep "${dep%.zig}" -Mroot="$here/$test.zig" $options $flags -M"${dep%.zig}=$here/$dep"
    else
        set -- "$@" -Mroot="$here/$test.zig"
    fi
    $build_timeout "$@" || return 1
    ! uses_c "$mode" || link_c "$exe" "$image" ${csrc:+"$here/$csrc"}
}

# Whether the symbol search works in this mode: it must find std.gc in a program that does use it.
control() {
    [ -f "$work/$1/control" ] && return "$(cat "$work/$1/control")"
    mkdir -p "$work/$1/heap_basic"
    # In a subshell, because `build` sets variables of the current test.
    (directives="" && build "$1" heap_basic && grep -aq "$symbols" "$image") >"$work/$1/control.log" 2>&1
    echo $? >"$work/$1/control"
    return "$(cat "$work/$1/control")"
}

report() {
    printf '%-7s %-7s %-20s %s\n' "$1" "$2" "$3" "$4"
    case $1 in
        PASS) passed=$((passed + 1)) ;;
        FAIL) failed=$((failed + 1)) failures="$failures $2/$3" ;;
        BROKEN) broken=$((broken + 1)) failures="$failures $2/$3" ;;
        SKIP) skipped=$((skipped + 1)) ;;
    esac
    [ -n "$5" ] && [ -s "$5" ] && { [ "$1" != PASS ] || [ $verbose = 1 ]; } && head -n 12 "$5" | cut -c1-300 | sed 's/^/          | /'
    return 0
}

run_one() {
    mode=$1 test=$2 dir=$work/$1/$2
    if [ ! -f "$here/$test.zig" ]; then
        report FAIL "$mode" "$test" "no such test"
        return
    fi
    directives=$(sed -n 's,^// gc-test: *,,p' "$here/$test.zig")
    needs="needs $(directive needs)"
    expect=$(directive expect)
    message=$(printf '%s' "${expect#*:}" | tr _ ' ')
    mkdir -p "$dir"
    build "$mode" "$test" >"$dir/build.log" 2>&1
    built=$?
    case $expect in
        compile-error:*)
            if [ $built = 0 ]; then
                report FAIL "$mode" "$test" "compiled, but must be rejected"
            elif grep -q "$test\.zig:[0-9]*:[0-9]*: error: .*$message" "$dir/build.log"; then
                report PASS "$mode" "$test" "rejected as expected"
            else
                report FAIL "$mode" "$test" "rejected for another reason" "$dir/build.log"
            fi
            return ;;
    esac
    if [ $built != 0 ]; then
        report BROKEN "$mode" "$test" "does not compile ($needs)" "$dir/build.log"
        return
    fi
    limit=$(directive timeout)
    { # The braces keep the shell's own message about a killed program off the terminal.
        (ulimit -c 0; ulimit -v "$vmem"; cd "$dir" && exec timeout -k 5 "${limit:-60}" "$exe")             >"$dir/run.log" 2>&1 </dev/null
        status=$?
    } 2>/dev/null
    case $expect in
        panic:*)
            if [ $status = 134 ] && grep -q "panic: $message" "$dir/run.log"; then
                report PASS "$mode" "$test" "panicked as expected"
            else
                report FAIL "$mode" "$test" "status $status, expected the panic '$message' ($needs)" "$dir/run.log"
            fi
            return ;;
    esac
    case $status in
        0) ;;
        124 | 137) report FAIL "$mode" "$test" "no result after ${limit:-60} s ($needs)" "$dir/run.log"; return ;;
        *) report FAIL "$mode" "$test" "status $status ($needs)" "$dir/run.log"; return ;;
    esac
    if [ "$expect" = no-gc-symbols ]; then
        found=$(grep -ac "$symbols" "$image")
        if ! control "$mode"; then
            report FAIL "$mode" "$test" "the control program has no std.gc symbols either: the check proves nothing"
            return
        elif [ "$found" != 0 ]; then
            report FAIL "$mode" "$test" "contains std.gc ($found matches)"
            return
        fi
    fi
    report PASS "$mode" "$test" "" "$dir/run.log"
}

describe
for mode in $modes; do
    if uses_c "$mode" && ! command -v "$CC" >/dev/null; then
        for test in "$@"; do report SKIP "$mode" "$test" "$CC not found"; done
        continue
    fi
    mkdir -p "$work/$mode"
    for test in "$@"; do run_one "$mode" "${test%.zig}"; done
done

echo "$passed passed, $failed failed, $broken did not compile, $skipped skipped"
[ -n "$failures" ] && echo "not passed:$failures"
[ $((failed + broken)) = 0 ] || exit 1
[ $skipped = 0 ] || exit 3
[ $passed != 0 ] || exit 1
exit 0
