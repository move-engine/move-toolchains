# Requires PowerShell 7 on native Windows x64.
#   -MeasureOnly                             Report capacity, without downloading anything.
#   -Baseline                                Check the published move.4 package, not move.6.
#   -ArchivePath <zip> -Sha256 <bound-sha256>  Check a move.6 release candidate.
# -WorkRoot defaults to RUNNER_TEMP. Full QA needs Node.js 22+, Git and Windows tar.
# The baseline also needs the published move.4 commit in this Git checkout.
# This is a check of an already packaged compiler, not the release bootstrap.
#Requires -Version 7.0
[CmdletBinding(DefaultParameterSetName = 'Candidate')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Measure')][switch]$MeasureOnly,
    [Parameter(Mandatory, ParameterSetName = 'Baseline')][switch]$Baseline,
    [Parameter(Mandatory, ParameterSetName = 'Candidate')][string]$ArchivePath,
    [Parameter(Mandatory, ParameterSetName = 'Candidate')][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$Sha256,
    [string]$WorkRoot = $env:RUNNER_TEMP
)

$ErrorActionPreference = 'Stop'
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64' -or
    [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
    throw 'Native Windows x64 PowerShell is required.'
}
if (!$WorkRoot) { $WorkRoot = [IO.Path]::GetTempPath() }
$WorkRoot = (Get-Item -LiteralPath $WorkRoot).FullName
$avx2 = [System.Runtime.Intrinsics.X86.Avx2]::IsSupported
Write-Host "Native Windows x64; logical CPUs=$([Environment]::ProcessorCount); AVX2=$avx2; work root=$WorkRoot"
foreach ($drive in [IO.DriveInfo]::GetDrives()) {
    if ($drive.DriveType -eq 'Fixed' -and $drive.IsReady) {
        $free = $drive.AvailableFreeSpace
        Write-Host ('{0} {1} bytes free ({2:F2} GiB)' -f $drive.Name, $free, ($free / 1GB))
    }
}
if ($MeasureOnly) { return }
if (!$avx2) { throw 'This runner cannot execute the native AVX2 alignment test.' }

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).Path
$node = (Get-Command node.exe).Source
$git = (Get-Command git.exe).Source
$nodeArguments = @($root, $WorkRoot, $git, $PSCmdlet.ParameterSetName)
if (!$Baseline) {
    $inputPath = (Get-Item -LiteralPath $ArchivePath).FullName
    $expectedHash = $Sha256.ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) { throw "Archive SHA-256 mismatch: expected $expectedHash, got $actualHash" }
    $nodeArguments += $inputPath, $expectedHash
}

# Reuse the release receipt, ZIP inspection, PE closure and compiler regression libraries.
@'
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {mkdir, mkdtemp, readFile, realpath, rm, stat, writeFile} from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL} from 'node:url';

const [root, workRoot, git, mode, inputPath, expectedHash] = process.argv.slice(2);
assert.equal(process.platform, 'win32');
assert.equal(process.arch, 'x64');
const baseline = mode === 'Baseline';
const revision = baseline ? 'move.4' : 'move.6';
const regressions = ['gcc-pr125302', 'gcc-pr125302_part', 'gcc-abi-empty-1', 'gcc-abi-empty-2',
    'gcc-vla-1', 'gcc-vla-2', 'gcc-lambda-14-cxx20', 'gcc-lambda-14-cxx26'];
const sourceRevision = baseline ? '12af082a5ce26a882b3370e16da8d2143e8a7f10'
    : '459b428ff0354c430137c97fd46f07c2d197fc1f';
const baselineRelease = '2bf5e3f898e29e3b907410e3797a812c8137c64a';
const profile = 'windows-x86_64-ucrt64';
const container = `gcc-16.2.0-${revision}`;
const system = path.join(process.env.SystemRoot, 'System32');
const tar = path.join(system, 'tar.exe');
const tool = name => import(pathToFileURL(path.join(root, 'tools', name)).href);
const {verifyBuildReceipt, canonicalJson} = await tool('build-receipt.mjs');
const {inspectPortableArchive} = await tool('archive-inspection.mjs');
const {qualifyImportStd} = await tool('qualify-gcc-import-std.mjs');
const {auditWindowsPeTree} = await tool('qualify-gcc-windows.mjs');

function run(program, args, env, cwd) {
    const result = spawnSync(program, args, {cwd, env, encoding: 'utf8', maxBuffer: 128 * 1024 * 1024});
    if (result.error) throw result.error;
    if (result.status !== 0) {
        throw new Error(`${program} ${JSON.stringify(args)} failed (${result.status ?? result.signal})\n` +
            `${result.stdout}${result.stderr}`);
    }
    return result.stdout;
}

async function verifyReceipt(install) {
    const {receipt, sha256} = await verifyBuildReceipt(install);
    assert.equal(receipt.component, 'gcc');
    assert.equal(receipt.componentVersion, '16.2.0');
    assert.equal(receipt.packageRevision, revision);
    assert.equal(receipt.profile, profile);
    assert.equal(receipt.source.revision, sourceRevision);
    if (baseline) {
        assert.equal(sha256, '5ac4d78a11083e07eca218594a9d8815e694380a7b9636be1c0eef4a1d7a5d5a');
    } else {
        const {loadGccRecipe} = await tool('gcc-recipe.mjs');
        const {recipe, digest} = await loadGccRecipe(path.join(root, 'recipes/gcc', `${profile}.json`));
        assert.equal(recipe.packageRevision, revision);
        assert.equal(recipe.source.revision, sourceRevision);
        assert.equal(receipt.manifestDigest, digest, 'receipt must bind the checked-in recipe');
        const operation = id => recipe.profile.phases.flatMap(phase => phase.operations)
            .find(candidate => candidate.id === id);
        assert.deepEqual(receipt.source, {...recipe.source,
            preparedTree: operation('prepare-gcc.apply-exact-patch-set').expectedTree});
        assert.equal(receipt.sourceDateEpoch, recipe.sourceDateEpoch);
        assert.deepEqual(receipt.build.configure, operation('configure-gcc.configure').arguments);
        assert.deepEqual(receipt.build.buildCommands, [['make', ...operation('build-gcc.profiledbootstrap').arguments]]);
        assert.deepEqual(receipt.build.installCommands, [['make', ...operation('install-gcc.install').arguments]]);
        const lock = recipe.profile.builder.lock;
        const builder = `${lock.id}@sha256:${lock.sha256}`;
        assert.equal(receipt.build.bootstrap.identity, builder);
        assert.equal(receipt.environment.builderIdentity, builder);
        assert.deepEqual(receipt.environment.variables, recipe.profile.environment);
        for (const dependency of recipe.dependencies) {
            assert.equal(canonicalJson(receipt.dependencies.find(entry => entry.id === dependency.id)),
                canonicalJson(dependency));
        }
        for (const id of regressions) {
            assert.ok(receipt.qualification.cases.some(entry => entry.id === id &&
                entry.required === true && entry.status === 'passed'), `missing required receipt result: ${id}`);
        }
    }
    console.log(`Verified ${revision} build receipt ${sha256}, installed tree ${receipt.installedTree.digest}`);
}

async function prepareTests(scratch, hostEnv) {
    const source = path.join(scratch, 'source');
    const modules = path.join(source, 'gcc/testsuite/g++.dg/modules');
    await mkdir(modules, {recursive: true});
    const groups = {
        'local-static-1': ['a.C', 'b.C', 'c.C'],
        'merge-bindings-1': ['a.C', 'b.C', 'c.C'],
        'reflect-2': ['a.H', 'b.C', 'c.C'],
        'reflect-3': ['a.H', 'b.C', 'c.C'],
        'reflect-4': ['a.C', 'b.C'],
        'reflect-5': ['a.C', 'b.C', 'c.C', 'd.C'],
    };
    const names = [];
    if (!baseline) {
        const parts = ['a.C', 'b.C', 'c.C', 'd.C', 'e.C', 'f.C'];
        groups.pr125302 = groups.pr125302_part = parts;
        groups['lambda-14'] = ['a.C', 'b.C', 'c.C', 'd.C'];
        for (const group of ['abi-empty-1', 'abi-empty-2', 'vla-1', 'vla-2']) {
            groups[group] = ['a.C', 'b.C'];
        }
        names.push('pr125302.h', 'abi-empty-2.H');
    }
    for (const [group, parts] of Object.entries(groups)) {
        for (const part of parts) names.push(`${group}_${part}`);
    }
    // Fetch only these public test inputs, not the full GCC source checkout.
    const url = `https://raw.githubusercontent.com/move-engine/gcc/${sourceRevision}/gcc/testsuite/g%2B%2B.dg/modules/`;
    for (let index = 0; index < names.length; index += 8) {
        await Promise.all(names.slice(index, index + 8).map(async name => {
            const response = await fetch(url + name, {redirect: 'error', signal: AbortSignal.timeout(30_000)});
            if (!response.ok) throw new Error(`Cannot fetch ${url}${name}: HTTP ${response.status}`);
            await writeFile(path.join(modules, name), new Uint8Array(await response.arrayBuffer()));
        }));
    }
    const patch = 'patches/gcc/0003-windows-pr54412-overaligned-stack-slots-gcc-16.2.patch';
    const readPublished = file => run(git, ['-C', root, 'show', `${baselineRelease}:${file}`], hostEnv, scratch);
    let alignmentPatch = path.join(root, patch);
    let moduleQualifier = path.join(root, 'tools/qualify-gcc-modules.mjs');
    if (baseline) {
        alignmentPatch = path.join(scratch, 'alignment.patch');
        moduleQualifier = path.join(scratch, 'qualify-gcc-modules.mjs');
        await writeFile(alignmentPatch, readPublished(patch));
        await writeFile(moduleQualifier, readPublished('tools/qualify-gcc-modules.mjs'));
    } else {
        run(git, ['apply', path.join(root, 'patches/gcc/0004-windows-abi-empty-llp64.patch')], hostEnv, source);
    }
    run(git, ['apply', '--include=gcc/testsuite/g++.target/i386/pr54412-*.C', alignmentPatch], hostEnv, source);
    return {source, moduleQualifier};
}

async function qualifyCompiler(install, scratch, hostEnv) {
    const bin = path.join(install, 'bin');
    const env = {...hostEnv, PATH: `${bin};${system}`};
    const gcc = path.join(bin, 'gcc.exe');
    const gxx = path.join(bin, 'g++.exe');
    const runHere = (program, args) => run(program, args, env, scratch);
    const banner = runHere(gxx, ['--version']).split(/\r?\n/, 1)[0];
    assert.ok(banner.includes(`(Move GCC 16.2.0 ${revision})`), `unexpected GCC banner: ${banner}`);
    assert.equal(runHere(gxx, ['-dumpfullversion']).trim(), '16.2.0');
    assert.equal(runHere(gxx, ['-dumpmachine']).trim(), 'x86_64-w64-mingw32');
    for (const name of ['cc1plus', 'ld']) {
        const selected = await realpath(path.resolve(scratch, runHere(gxx, [`-print-prog-name=${name}`]).trim()));
        const relative = path.relative(install, selected);
        assert.ok(!relative.startsWith('..') && !path.isAbsolute(relative), `external ${name}: ${selected}`);
    }
    const {source, moduleQualifier} = await prepareTests(scratch, hostEnv);
    const {qualifyGccModules} = await import(pathToFileURL(moduleQualifier).href);
    function compileAndRun(compiler, args, name) {
        runHere(compiler, [...args, '-o', name]);
        return runHere(path.join(scratch, name), []);
    }
    await writeFile(path.join(scratch, 'ucrt.c'), '#include <stdio.h>\nint main(void) { puts("move-gcc-c"); }\n');
    assert.equal(compileAndRun(gcc, ['-std=c11', 'ucrt.c'], 'ucrt.exe').trim(), 'move-gcc-c');
    assert.match(runHere(path.join(bin, 'objdump.exe'), ['-p', 'ucrt.exe']),
        /DLL Name:\s*(?:ucrtbase\.dll|api-ms-win-crt-[\w-]+\.dll)\b/i,
        'C executable must import UCRT');
    await writeFile(path.join(scratch, 'smoke.cpp'),
        '#include <string>\n#include <vector>\nint main() { std::vector<std::string> v{"move"}; return v[0] == "move" ? 0 : 1; }\n');
    compileAndRun(gxx, ['-std=c++26', 'smoke.cpp'], 'smoke.exe');
    await writeFile(path.join(scratch, 'reflection.cpp'), `#include <meta>
#include <string_view>
struct Record { int Value; };
consteval bool reflects() {
    auto members = std::meta::nonstatic_data_members_of(
        ^^Record, std::meta::access_context::unchecked());
    return members.size() == 1 && members[0] == ^^Record::Value &&
        std::meta::identifier_of(members[0]) == std::string_view("Value");
}
static_assert(reflects());
int main() { return reflects() ? 0 : 1; }
`);
    compileAndRun(gxx, ['-std=c++26', '-freflection', 'reflection.cpp'], 'reflection.exe');
    await writeFile(path.join(scratch, 'move.smoke.cppm'),
        'export module Move.Smoke;\nexport int MoveSmoke() { return 42; }\n');
    await writeFile(path.join(scratch, 'module.cpp'),
        'import Move.Smoke;\nint main() { return MoveSmoke() == 42 ? 0 : 1; }\n');
    runHere(gxx, ['-std=c++26', '-fmodules', '-x', 'c++', '-c', 'move.smoke.cppm', '-o', 'move.smoke.o']);
    compileAndRun(gxx, ['-std=c++26', '-fmodules', 'module.cpp', 'move.smoke.o'], 'module.exe');
    console.log('PASS: bundled GCC tools, UCRT C, C++, reflection and module smoke tests');
    const cases = [
        ...await qualifyImportStd(install, source, scratch, env),
        ...await qualifyGccModules(install, source, scratch, env),
    ];
    if (!baseline) {
        for (const id of regressions) {
            assert.ok(cases.includes(id), `regression group did not run: ${id}`);
        }
    }
    console.log(`PASS: ${cases.join(', ')}`);

    const alignment = path.join(source, 'gcc/testsuite/g++.target/i386');
    const avx = ['-O2', '-mavx2', '-std=gnu++17', '-fno-omit-frame-pointer'];
    for (const suffix of ['', '-2']) {
        const file = `pr54412-anonymous-temp${suffix}.C`;
        runHere(gxx, [...avx, '-masm=intel', ...(suffix ? ['-fno-strict-aliasing'] : []),
            '-S', path.join(alignment, file), '-o', 'pr54412.s']);
        const asm = await readFile(path.join(scratch, 'pr54412.s'), 'utf8');
        assert.doesNotMatch(asm, /vmovdqa\s+YMMWORD PTR -\d+\[rbp\]/i, file);
        if (suffix) {
            assert.doesNotMatch(asm, /lea\s+r8,\s*63\[rsp\]|and\s+r8,\s*-32|vmovdqa\s+YMMWORD PTR \[r8\],\s*ymm0/i, file);
        }
    }
    compileAndRun(gxx, [...avx, path.join(alignment, 'pr54412-overaligned-byref.C')], 'pr54412-overaligned-byref.exe');
    console.log('PASS: PR54412 assembly guards and native AVX2 executable');
    const peImports = await auditWindowsPeTree(install, env);
    console.log(`PASS: PE runtime closure for ${Object.keys(peImports).length} packaged binaries`);
}

const scratch = await mkdtemp(path.join(workRoot, 'Move GCC QA '));
try {
    const hostEnv = {SystemRoot: process.env.SystemRoot, PATH: system,
        TEMP: scratch, TMP: scratch, LC_ALL: 'C',
        GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: 'NUL'};
    let archive = inputPath;
    let digest = expectedHash;
    if (baseline) {
        const {downloadExactHttpsAsset} = await tool('gcc-build-io.mjs');
        const file = `${container}-${profile}.zip`;
        archive = path.join(scratch, file);
        digest = 'b63389cf21c8065e80b3f0bf34952eb352f3bb1cbe095375e36a2bec1103ca62';
        await downloadExactHttpsAsset({bytes: 173231388, sha256: digest,
            url: `https://github.com/move-engine/move-toolchains/releases/download/toolchains-2026.12.27/${file}`},
        archive, {signal: AbortSignal.timeout(10 * 60_000)});
    }
    console.log(`Verifying ${revision} ZIP: ${(await stat(archive)).size} bytes, SHA-256 ${digest}`);
    const archiveRoot = `${container}/install`;
    const entries = inspectPortableArchive(archive, (_, args) => run(tar, args, hostEnv, scratch));
    for (const entry of entries) {
        assert.ok((entry.type === 'directory' && (entry.path === container || entry.path === archiveRoot)) ||
            (['file', 'directory'].includes(entry.type) && entry.path.startsWith(`${archiveRoot}/`)),
        `unexpected archive entry: ${entry.type} ${entry.path}`);
    }
    run(tar, ['-xf', archive, '-C', scratch], hostEnv, scratch);
    const install = path.join(scratch, archiveRoot);
    await verifyReceipt(install);
    await qualifyCompiler(install, scratch, hostEnv);
    console.log(baseline ? 'PASS: released move.4 baseline only; PR125302 not run and no move.6 result.'
        : 'PASS: move.6 archive verified and public native Windows regressions passed.');
} finally {
    await rm(scratch, {recursive: true, force: true});
}
'@ | & $node --input-type=module - @nodeArguments
if ($LASTEXITCODE -ne 0) { throw "Native Windows QA failed (Node exit $LASTEXITCODE)." }
