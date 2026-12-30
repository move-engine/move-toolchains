#!/usr/bin/env bash

set -Eeuo pipefail
export LC_ALL=C

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

kit=$1
build="$kit/build/gcc"
modules="$kit/source/gcc/testsuite/g++.dg/modules"
suite=move-module-tests
results="$build/$suite/g++"
[[ "$(getconf GNU_LIBC_VERSION)" == 'glibc 2.35' ]] || fail 'expected glibc 2.35'
[[ -x "$build/xg++" && -x "$build/cc1plus" ]] || fail 'the bootstrapped C++ compiler is missing'
[[ ! -e "$build/$suite" ]] || fail 'the module test results directory already exists'
dpkg-query -W dejagnu expect

# modules.exp selects a whole group by its _a source. imp-member-3.H stands alone.
shopt -s nullglob
seeds=("$modules"/merge-21_a.C "$modules"/imp-member-*_a.[CH] "$modules"/imp-member-3.H
    "$modules"/lambda-*_a.[CH] "$modules"/vla-{1,2}_a.C "$modules"/abi-empty-{1,2}_a.C
    "$modules"/{pmf-1,vtt-2,tdef-7}_a.H "$modules"/{inst-1,part-3}_a.C)
[[ -f "$modules/imp-member-1_a.C" && -f "$modules/lambda-14_a.C" ]] \
    || fail 'required imported-member or lambda coverage is missing from the GCC checkout'
for seed in "${seeds[@]}"; do
    [[ -f "$seed" ]] || fail "module test source is missing: $seed"
done
names=("${seeds[@]##*/}")

# Run one harness instance. Let GCC choose its normal test standards and use its
# build-tree headers and libraries. DejaGNU takes the file list as one argument.
make_log="$HOME/check-g++.log"
MAKEFLAGS= MFLAGS= timeout --kill-after=15s 5m make -C "$build" check-g++ \
    "TESTSUITEDIR=$suite" "RUNTESTFLAGS=--all 'modules.exp=${names[*]}'" 2>&1 | tee "$make_log"
# GCC's make recipe ignores runtest's exit code. Do not ignore it here.
if grep -E '^make(\[[0-9]+\])?:.*Error [0-9]+ \(ignored\)' "$make_log"; then
    fail 'GCC ignored a test command failure. See the DejaGNU reports.'
fi
[[ -s "$results/g++.log" && -s "$results/g++.sum" ]] || fail 'DejaGNU did not write both reports'

python3 - "$results/g++.sum" "$build/xg++" "${seeds[@]}" <<'PY'
from collections import defaultdict
from pathlib import Path
import re
import sys

report, compiler, *seeds = sys.argv[1:]
lines = Path(report).read_text(errors="replace").splitlines()
passes = defaultdict(list)


def fail(message):
    sys.exit(f"error: {message}")


if not any(line.strip() == "=== g++ Summary ===" for line in lines) or not any(
    line.startswith(compiler + " ") and "version" in line for line in lines
):
    fail("DejaGNU did not finish with the bootstrapped C++ compiler")

for line in lines:
    if re.match(r"(?:FAIL|[KX](?:PASS|FAIL)|UNRESOLVED|UNSUPPORTED|UNTESTED|ERROR):", line):
        fail(line)
    if line.startswith("PASS:"):
        match = re.fullmatch(r"PASS: g\+\+\.dg/modules/(\S+)\s+(.+)", line)
        if not match:
            fail(f"Unexpected result outside modules.exp: {line}")
        name, result = match.groups()
        passes[name].append(result)

for seed in map(Path, seeds):
    group = seed.stem.removesuffix("_a")
    units = sorted(seed.parent.glob(f"{group}_[a-z].[CHX]")) if group != seed.stem else [seed]
    action = None
    runs = sum("(test for excess errors)" in result for result in passes[seed.name])
    if not runs:
        fail(f"No successful compilation for {seed.name}")
    for unit in units:
        source = unit.read_text()
        results = passes.pop(unit.name, [])
        if sum("(test for excess errors)" in result for result in results) != runs:
            fail(f"Missing successful compilation for {unit.name}")
        scans = len(re.findall(r"\{\s*dg-final\s+\{\s*scan-lang-dump(?:-not|-times)?\s", source))
        if sum(bool(re.search(r"\bscan-lang-dump(?:-not|-times)?\s", result)) for result in results) != runs * scans:
            fail(f"Missing dump assertion result for {unit.name}")
        directive = re.search(r"\{\s*dg-module-do\s+(link|run)\s*\}", source)
        if directive:
            action = directive[1]
    if action:
        results = passes.pop(group, [])
        if sum(result == "link" or result.endswith(" link") for result in results) != runs:
            fail(f"Missing successful link for {group}")
        if action == "run" and sum(result == "execute" or result.endswith(" execute") for result in results) != runs:
            fail(f"Missing successful execution for {group}")

if passes:
    fail(f"Unexpected results for: {', '.join(sorted(passes))}")
print(f"DejaGNU passed all {len(seeds)} selected module tests and their dump assertions")
PY
