#!/usr/bin/env bash

set -Eeuo pipefail

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

[[ $# == 2 && $2 == --accept-cost ]] || fail 'usage: bash tools/linux/ci-gcc.sh 2.35|2.38 --accept-cost'
floor=$1
case "$floor" in
    2.35) distro=2204 ;;
    2.38) distro=2310 ;;
    *) fail 'expected glibc floor 2.35 or 2.38' ;;
esac
[[ "$(uname -m)" == x86_64 ]] || fail 'a native Linux x86-64 runner is required'
[[ ${RUNNER_TEMP:-} == /* && -d "$RUNNER_TEMP" ]] || fail 'RUNNER_TEMP must be an absolute directory'

recipe=$(pwd -P)
build_script=tools/linux/build-gcc.sh
[[ -f "$build_script" ]] || fail 'run from the toolchain recipe repository root'
revision=$(sed -n 's/^readonly expected_revision="\([0-9a-f]\{40\}\)"$/\1/p' "$build_script")
[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "could not read the exact GCC pin from $build_script"

df -hP "$RUNNER_TEMP"
(( $(df -Pk "$RUNNER_TEMP" | awk 'END {print $4}') >= 40 * 1024 * 1024 )) \
    || fail 'need at least 40 GiB free for a profiled bootstrap'
work=$(mktemp -d "$RUNNER_TEMP/gcc-glibc${floor}.XXXXXX")
readonly jobs=4
kit="/opt/move-toolchains/gcc-16.2.0-move.6-glibc${floor}"
output="$RUNNER_TEMP/artifacts"
archive="gcc-16.2.0-move.6-linux-x86_64-glibc${floor}-unqualified.tar.gz"
mkdir -p "$output" "$work/home"
[[ ! -e "$output/$archive" && ! -e "$output/$archive.sha256" ]] || fail 'handoff archive already exists'

run_logged() {
    local log=$1
    shift
    printf '%s: %s\n' "${log##*/}" "$log"
    if ! "$@" > "$log" 2>&1; then
        tail -n 60 "$log" >&2
        fail "see $log"
    fi
    tail -n 12 "$log"
}

# Fetch only the public commit and the checksum-pinned, glibc-compatible Node runtime.
readonly gcc_url=https://github.com/move-engine/gcc.git
readonly node_release=node-v24.20.0-linux-x64
readonly node_sha256=2f2c0da162318f0de47665410c7c8c2ed3d36c8f3105de4bbc61176c70a7cbf2
run_logged "$RUNNER_TEMP/gcc-source.log" bash -euc '
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
    git init --quiet "$1/source"
    git -C "$1/source" fetch --depth=1 --no-tags "$2" "$3"
    git -C "$1/source" checkout --detach FETCH_HEAD
' _ "$work" "$gcc_url" "$revision"
run_logged "$RUNNER_TEMP/gcc-node.log" bash -euc '
    cd "$1"
    curl --proto "=https" --proto-redir "=https" --fail --silent --show-error --location \
        --output "$2.tar.xz" "https://nodejs.org/dist/v24.20.0/$2.tar.xz"
    printf "%s  %s.tar.xz\n" "$3" "$2" | sha256sum --check --strict
    tar -xJf "$2.tar.xz" --strip-components=2 "$2/bin/node"
    rm "$2.tar.xz"
' _ "$work" "$node_release" "$node_sha256"

make_builder() {
    local release=$1
    run_logged "$RUNNER_TEMP/gcc-image-ubuntu${release}.log" docker build \
        --platform linux/amd64 --progress plain --file "tools/linux/Dockerfile.gcc-ubuntu${release}" \
        --tag "move-gcc-hosted:ubuntu${release}" tools/linux
}
make_builder "$distro"
builder="move-gcc-hosted:ubuntu${distro}"
dockerfile="tools/linux/Dockerfile.gcc-ubuntu${distro}"
base_image=$(awk '$1 == "FROM" { print $2; exit }' "$dockerfile")
[[ "$base_image" =~ ^ubuntu@sha256:[0-9a-f]{64}$ ]] || fail "unexpected base image in $dockerfile"
image_id=$(docker image inspect --format '{{.Id}}' "$builder")
{
    printf 'build_image=%s\nbuilder_image_id=%s\n' "$base_image" "$image_id"
    printf 'source_repository=%s\nsource_revision=%s\n' "$gcc_url" "$revision"
    printf 'container_build_root=%s\njobs=%s\n' "$kit" "$jobs"
    printf 'regression_node=%s\nregression_node_sha256=%s\n' "$node_release" "$node_sha256"
} > "$work/builder-image.txt"

if [[ "$floor" == 2.35 ]]; then
    # Prepare the test-only dependencies before spending time on the bootstrap.
    test_image="${builder}-dejagnu"
    run_logged "$RUNNER_TEMP/gcc-dejagnu-image.log" timeout --kill-after=15s 5m \
        docker build --platform linux/amd64 --progress plain --tag "$test_image" \
        --build-arg "BUILDER=$builder" - <<'DOCKERFILE'
ARG BUILDER
FROM ${BUILDER}
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends dejagnu \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE
    trap 'docker image rm "$test_image" >/dev/null || true' EXIT
fi

# Both the build and the public checks run without network access.
container=(docker run --rm --init --network none --user "$(id -u):$(id -g)" --workdir /recipe
    --mount "type=bind,src=$recipe,dst=/recipe,readonly"
    --mount "type=bind,src=$work/node,dst=/usr/local/bin/node,readonly")
native=(--mount "type=bind,src=$work,dst=$kit" --env "HOME=$kit/home" "$builder")
printf 'Available space on the GCC build volume:\n'
df -hP "$work" | tee "$RUNNER_TEMP/gcc-disk.log"
# Wait for the build recipe's log tee to close stdout before exiting the container.
run_logged "$RUNNER_TEMP/gcc-build.log" "${container[@]}" "${native[@]}" \
    bash -o pipefail -c 'bash "$@" | cat' _ \
    "$build_script" --root "$kit" --expected-glibc "$floor" --jobs "$jobs"

check_upstream_modules() (
    local result=0 suffix reports="$work/build/gcc/move-module-tests/g++"
    (run_logged "$RUNNER_TEMP/gcc-dejagnu-check-g++.log" "${container[@]}" \
        --mount "type=bind,src=$work/source,dst=$kit/source,readonly" \
        --mount "type=bind,src=$work/install,dst=$kit/install,readonly" \
        --mount "type=bind,src=$work/build,dst=$kit/build" \
        --env HOME=/tmp --env USER=gcc-tests "$test_image" \
        bash tools/linux/check-gcc-modules.sh "$kit") || result=$?

    # Retain partial reports on failure too. Keep them out of the handoff archive.
    for suffix in log sum; do
        if [[ -f "$reports/g++.$suffix" ]]; then
            cp -- "$reports/g++.$suffix" "$RUNNER_TEMP/gcc-dejagnu-g++.$suffix" \
                || fail "could not retain the DejaGNU .$suffix report"
        fi
    done
    return "$result"
)

module_checks=0
if [[ "$floor" == 2.35 ]]; then
    check_upstream_modules || module_checks=$?
fi
rm -rf -- "$work/build"

check_public_regressions() {
    local log=$1 install=$2 source=$3 scratch=$4 runtime=$5 audit_floor=$6
    shift 6
    run_logged "$log" "${container[@]}" -i "$@" \
        node --input-type=module - "$install" "$source" "$scratch" "$runtime" "$audit_floor" <<'JS'
import {mkdir} from "node:fs/promises";
import {auditElfTree} from "./tools/elf-compatibility.mjs";
import {detectLinuxLibc} from "./tools/host-compatibility.mjs";
import {qualifyImportStd} from "./tools/qualify-gcc-import-std.mjs";
import {qualifyGccModules} from "./tools/qualify-gcc-modules.mjs";

const [install, source, scratch, expectedRuntime, auditFloor] = process.argv.slice(2);
const runtime = detectLinuxLibc();
if (runtime.family !== "glibc" || runtime.version !== expectedRuntime) {
    throw new Error(`expected glibc ${expectedRuntime}, found ${runtime.family} ${runtime.version}`);
}
const environment = {
    LANG: "C.UTF-8",
    LC_ALL: "C.UTF-8",
    HOME: process.env.HOME,
    PATH: `${install}/bin:/usr/bin:/bin`,
    LD_LIBRARY_PATH: `${install}/lib64:${install}/lib`,
};
console.log(`host runtime: glibc ${runtime.version}`);
await mkdir(scratch);
for (const check of [qualifyGccModules, qualifyImportStd]) {
    for (const id of await check(install, source, scratch, environment)) console.log(`passed: ${id}`);
}
if (auditFloor) {
    const audit = await auditElfTree(install, auditFloor);
    console.log(`ELF audit: ${audit.elfCount} files, maximum required GLIBC_${audit.newestRequiredGlibc}`);
}
JS
}

native_log=gcc-native-public-regressions.log
check_public_regressions "$RUNNER_TEMP/$native_log" "$kit/install" "$kit/source" \
    "$kit/native-checks" "$floor" '' "${native[@]}"
logs=("$native_log")

if [[ "$floor" == 2.35 ]]; then
    # Prove the relocated compiler on glibc 2.38 without changing the raw install.
    proof="$work/proof"
    relocated='/proof/relocated GCC/install'
    mkdir -p "$proof/home" "$proof/relocated GCC"
    cp -a --reflink=auto "$work/install" "$proof/relocated GCC/"
    proof_mount=(--mount "type=bind,src=$proof,dst=/proof" --env HOME=/proof/home)
    run_logged "$RUNNER_TEMP/gcc-proof-normalization.log" "${container[@]}" -i \
        "${proof_mount[@]}" "$builder" node --input-type=module - "$relocated" <<'JS'
import {normalizeLinuxGccRuntime} from "./tools/gcc-linux-runtime.mjs";
await normalizeLinuxGccRuntime(process.argv[2]);
JS
    make_builder 2310
    cross_log=gcc-glibc2.35-on-2.38-public-regressions.log
    check_public_regressions "$RUNNER_TEMP/$cross_log" "$relocated" /gcc-source \
        '/proof/public checks' 2.38 2.35 "${proof_mount[@]}" \
        --mount "type=bind,src=$work/source,dst=/gcc-source,readonly" move-gcc-hosted:ubuntu2310
    logs+=("$cross_log")
fi

# This is a build handoff, not a release package or a qualification receipt.
# Trusted packaging must retain its full staged and extracted checks.
(
    cd "$work"
    printf '{"sourceRevision":"%s","sourceTree":"%s"}\n' "$revision" \
        "$(git -C source rev-parse 'HEAD^{tree}')" > source.json
    modules=gcc/testsuite/g++.dg/modules
    tar --sort=name --numeric-owner --owner=0 --group=0 -czf "$archive" \
        install build.log builder-packages.txt builder-image.txt source.json \
        -C source "$modules"/abi-empty-{1,2}_{a,b}.C "$modules/abi-empty-2.H" \
        "$modules"/vla-{1,2}_{a,b}.C \
        "$modules"/lambda-14_{a,b,c,d}.C \
        "$modules"/local-static-1_{a,b,c}.C -C "$RUNNER_TEMP" "${logs[@]}"
    sha256sum "$archive" > "$archive.sha256"
    mv "$archive" "$archive.sha256" "$output/"
)
printf 'Unqualified build handoff: %s/%s\n' "$output" "$archive"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf 'handoff_ready=true\n' >> "$GITHUB_OUTPUT"
fi
(( module_checks == 0 )) || fail 'the DejaGNU module gate failed. See the gcc-dejagnu logs.'
