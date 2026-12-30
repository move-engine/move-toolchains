// Test a relocated bootstrap against the published compiler for the same profile.
import assert from "node:assert/strict";
import {execFileSync, spawnSync} from "node:child_process";
import {createHash} from "node:crypto";
import {createReadStream, existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, writeFileSync} from "node:fs";
import path from "node:path";
import {fileURLToPath} from "node:url";
import {downloadExactHttpsAsset} from "./gcc-build-io.mjs";
import {qualifyImportStd} from "./qualify-gcc-import-std.mjs";
import {qualifyLambdaImports} from "./qualify-gcc-modules.mjs";

const windows = process.platform === "win32";
const exe = windows ? ".exe" : "";
const version = "16.2.0";
const revision = "move.6";
const baselineRelease = "8ebce58b3709fd1984ae190be0942390cd61d318";

// read_config sets overrun after issuing the version error. A later generic
// error is harmless, but a decoder failure alone must never count as a pass.
export function checkRejection(result, objectExists, writer, reader) {
    const lines = result.stderr.split(/\r?\n/);
    const error = lines.findIndex(line => line.endsWith(`error: compiled module is version ${writer}`));
    const note = lines.findIndex(line => line.endsWith(`note: compiler is version ${reader}`));
    const bad = lines.findIndex(line => line.includes("Bad file data"));
    const crashed = /internal compiler error|segmentation fault|please submit a full bug report/i.test(result.stderr);
    assert.ok(result.status === 1 && !crashed && !objectExists && error >= 0 && note > error && (bad < 0 || bad > error),
        `expected ${reader} to reject ${writer} before decoding (exit ${result.status}, object ${objectExists})\n${result.stderr}`);
}

async function prepare(root, profile) {
    // Keep the old reader fixed even after the release manifest advances.
    const manifest = JSON.parse(execFileSync("git", ["show", `${baselineRelease}:toolchains.json`],
        {cwd: new URL("../", import.meta.url), encoding: "utf8"}));
    const published = manifest.artifacts.find(a => a.component === "gcc" && a.profile === profile);
    assert.equal(published.derivation.sourceRevision, "e1f26923d0e863f1973bb35d3f98054c44073f7d");
    const archive = `gcc-${version}-${revision}-${profile}-unqualified.tar.gz`;
    const hash = createHash("sha256");
    for await (const chunk of createReadStream(path.join(root, archive))) hash.update(chunk);
    const sha256 = hash.digest("hex");
    assert.equal(readFileSync(path.join(root, `${archive}.sha256`), "utf8").trim(), `${sha256}  ${archive}`);
    const url = `https://github.com/move-engine/move-toolchains/releases/download/${manifest.release.tag}/${published.file}`;
    await downloadExactHttpsAsset({...published, url}, path.join(root, published.file), {signal: AbortSignal.timeout(600_000)});
    const tar = windows ? path.join(process.env.SystemRoot, "System32", "tar.exe") : "tar";
    for (const file of [published.file, archive]) execFileSync(tar, ["-xf", file], {cwd: root});
    const source = JSON.parse(readFileSync(path.join(root, "source.json"), "utf8"));
    if (windows) {
        const recipe = JSON.parse(readFileSync(new URL("../recipes/gcc/windows-x86_64-ucrt64.json", import.meta.url)));
        assert.equal(source.sourceRevision, recipe.source.revision);
        assert.equal(source.sourceTree, recipe.source.tree);
        assert.equal(source.preparedTree, recipe.profile.phases[3].operations[0].expectedTree);
    } else {
        assert.equal(source.sourceRevision, "459b428ff0354c430137c97fd46f07c2d197fc1f");
        assert.equal(source.sourceTree, "f395a1e6d25f6968e1b7c073bff14f91622bc591");
    }
    console.log(`${archive}: ${sha256}; baseline ${published.file}: ${published.sha256}`);
    writeFileSync(path.join(root, "inputs.json"), JSON.stringify({profile, archive, sha256, ...source,
        baseline: published.archiveRoot, baselineSha256: published.sha256}));
}

function compiler(install, stream) {
    const bin = path.join(install, "bin");
    const env = windows ? {SystemRoot: process.env.SystemRoot, TEMP: process.env.TEMP, TMP: process.env.TMP,
        PATH: `${bin};${process.env.SystemRoot}\\System32`} : {HOME: process.env.HOME,
        PATH: `${bin}:/usr/bin:/bin`, LD_LIBRARY_PATH: `${install}/lib64:${install}/lib`};
    env.LC_ALL = "C";
    const gxx = path.join(bin, "g++" + exe);
    function run(cwd, args, {program = gxx, expectSuccess = true} = {}) {
        const result = spawnSync(program, args, {cwd, env, encoding: "utf8", timeout: 120_000});
        if (result.error) throw result.error;
        if (result.signal || (expectSuccess && result.status !== 0)) {
            throw new Error(`${program} ${args.join(" ")} failed (${result.signal ?? result.status})\n${result.stdout}${result.stderr}`);
        }
        return result;
    }
    return {install, stream, env, run};
}

function checkPair(root, std, group, producer, other, candidate, optimization = "-O0") {
    // One directory per producer and optimization: both readers must see exactly the same CMI.
    const cwd = path.join(root, `${group}-${std}-${producer.stream}${optimization}`);
    mkdirSync(cwd);
    const input = part => path.join(root, "gcc/testsuite/g++.dg/modules", `${group}_${part}.C`);
    const flags = [`-std=${std}`, "-fmodules", optimization, "-c", "-fdiagnostics-color=never"];
    producer.run(cwd, [...flags, input("a"), "-o", "producer.o"]);
    assert.ok(readdirSync(path.join(cwd, "gcm.cache")).some(name => name.endsWith(".gcm")));
    const dump = group === "abi-empty-2" && std === "c++26";
    const args = [...flags, input("b")];
    producer.run(cwd, [...args, ...(dump ? ["-fdump-lang-module-alias", "-dumpbase", "abi2b"] : []), "-o", "control.o"]);
    assert.ok(existsSync(path.join(cwd, "control.o")));
    if (dump) {
        const matched = readdirSync(cwd).filter(name => name.endsWith(".module")).some(name =>
            readFileSync(path.join(cwd, name), "utf8").includes("named merge key (matched) type_decl:'::Empty'"));
        console.log(`${producer.stream} Empty merge observed: ${matched}`);
    }
    if (producer === candidate) {
        const app = path.join(cwd, "test" + exe);
        producer.run(cwd, ["producer.o", "control.o", "-o", app]);
        producer.run(cwd, [], {program: app});
        console.log(`PASS ${std} ${group} ${optimization} compile, link and run`);
    }
    if (group !== "abi-empty-1") return;
    const mixed = other.run(cwd, [...args, "-o", "mixed.o"], {expectSuccess: false});
    console.log(mixed.stderr);
    checkRejection(mixed, existsSync(path.join(cwd, "mixed.o")), producer.stream, other.stream);
    console.log(`PASS ${std} ${other.stream} rejected ${producer.stream} before decoding`);
    if (other === candidate) {
        const observed = other.run(cwd, [...args, "-fmodule-version-ignore", "-o", "ignored.o"], {expectSuccess: false});
        console.log(`Version override (observation): exit ${observed.status}\n${observed.stderr}`);
    }
}

async function qualify(root, profile) {
    const inputs = JSON.parse(readFileSync(path.join(root, "inputs.json"), "utf8"));
    assert.equal(inputs.profile, profile);
    const candidate = compiler(path.join(root, "install"), "16.102");
    const baseline = compiler(path.join(root, inputs.baseline), "16.2");
    const banner = candidate.run(root, ["--version"]).stdout.split(/\r?\n/)[0];
    console.log(banner);
    assert.ok(banner.includes(`Move GCC ${version} ${revision})`));
    for (const std of ["c++20", "c++26"]) {
        for (const group of ["abi-empty-1", "abi-empty-2"]) {
            checkPair(root, std, group, baseline, candidate, candidate);
            checkPair(root, std, group, candidate, baseline, candidate);
        }
    }
    const checks = [];
    for (const [group, std] of [["vla-1", "c++20"], ["vla-1", "c++26"], ["vla-2", "c++26"]]) {
        for (const optimization of ["-O0", "-O2"]) {
            checkPair(root, std, group, candidate, baseline, candidate, optimization);
            checks.push(`${group}-${std}${optimization}`);
        }
    }
    checks.push(...await qualifyLambdaImports(candidate.install, root, root, candidate.env));
    checks.push(...await qualifyImportStd(candidate.install, root, root, candidate.env));
    const format = path.join(root, "module linkage", "format" + exe);
    let runtime;
    if (windows) {
        const dlls = readdirSync(path.join(candidate.install, "bin")).filter(name => /^(libstdc\+\+-6|libwinpthread-1|libgcc_s_seh-1)\.dll$/i.test(name));
        const imports = candidate.run(root, ["-p", format], {program: path.join(candidate.install, "bin/objdump.exe")}).stdout;
        const dynamic = /DLL Name:\s*libstdc\+\+-6\.dll/i.test(imports);
        if (dynamic) assert.equal(dlls.length, 3, `incomplete Windows runtime: ${dlls}`);
        runtime = {linkage: dynamic ? "dynamic" : "static", dlls};
    } else {
        const libs = candidate.run(root, [format], {program: "/usr/bin/ldd"}).stdout;
        const resolved = libs.match(/libstdc\+\+\.so\.6 => (\S+)/)?.[1];
        assert.ok(resolved, libs);
        assert.equal(realpathSync(resolved), realpathSync(path.join(candidate.install, "lib64/libstdc++.so.6")), libs);
        runtime = {linkage: "dynamic", library: path.relative(candidate.install, realpathSync(resolved))};
    }
    const evidence = JSON.stringify({...inputs, version, revision, banner, runtime, moduleVersion: 160102,
        baselineModuleVersion: 160002, standards: ["c++20", "c++26"],
        checks: ["abi-empty-1", "abi-empty-2", "new-on-old", "old-on-new", ...checks]}, null, 2);
    writeFileSync(path.join(root, "qualification.json"), evidence + "\n");
    console.log(evidence, "\nSMOKE_DONE overall=0");
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    const [mode, root, profile] = process.argv.slice(2);
    assert.ok(path.isAbsolute(root));
    if (mode === "prepare") await prepare(root, profile);
    else if (mode === "qualify") await qualify(root, profile);
    else throw new Error("Expected prepare or qualify");
}
