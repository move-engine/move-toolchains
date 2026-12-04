import {spawnSync} from "node:child_process";
import {mkdir, writeFile} from "node:fs/promises";
import path from "node:path";
import {fileURLToPath} from "node:url";

const fixtures = fileURLToPath(new URL("../test/fixtures/gcc-import-std/", import.meta.url));

export async function qualifyImportStd(install, source, scratch, env) {
    const windows = process.platform === "win32";
    const compiler = path.join(install, "bin", windows ? "g++.exe" : "g++");
    const cwd = path.join(scratch, "module linkage");
    await mkdir(cwd);
    function compile(args) {
        const result = spawnSync(compiler, args, {cwd, env, encoding: "utf8"});
        if (result.error) throw result.error;
        if (result.status !== 0) throw new Error(result.stdout + result.stderr);
    }
    function linkAndRun(name, args) {
        const exe = path.join(cwd, name + (windows ? ".exe" : ""));
        compile([...args, "-o", exe]);
        const result = spawnSync(exe, [], {cwd, env, encoding: "utf8"});
        if (result.error) throw result.error;
        if (result.status !== 0) throw new Error(name + " failed: " + result.status + " " + result.stderr);
    }
    const cases = [];
    const modules = ["-std=c++26", "-fmodules", "-O3"];
    const unit = (file, obj, flags = []) =>
        compile([...modules, ...flags, "-x", "c++", "-c", file, "-o", obj]);
    unit(path.join(install, "include/c++/16.2.0/bits/std.cc"), "std.o");
    unit(path.join(fixtures, "fromstd.cppm"), "fromstd.o");
    unit(path.join(fixtures, "importstd.cpp"), "importstd.o", ["-DIMPORT_FIRST"]);
    linkAndRun("format", ["fromstd.o", "importstd.o", "std.o"]);
    cases.push("import-std-two-format-strings");

    for (const part of ["a", "b", "c"]) {
        unit(path.join(source, "gcc/testsuite/g++.dg/modules", "local-static-1_" + part + ".C"),
            part + ".o", ["-O0"]);
    }
    linkAndRun("guard", ["a.o", "b.o", "c.o"]);
    cases.push("imported-local-static-guard");

    unit(path.join(fixtures, "provider.cppm"), "provider.o", ["-flto"]);
    unit(path.join(fixtures, "importer.cpp"), "native.o");
    unit(path.join(fixtures, "header.cpp"), "lto.o", ["-flto"]);
    for (const [name, pair] of [["native-first", ["native.o", "lto.o"]],
        ["lto-first", ["lto.o", "native.o"]]]) {
        linkAndRun(name, ["-O3", "-flto", "-pthread", "provider.o", ...pair]);
        cases.push("mixed-tls-" + name);
    }
    if (windows) {
        await writeFile(path.join(cwd, "strong1.cpp"), "thread_local int conflict=1; int f(); int main(){return conflict+f();}\n");
        await writeFile(path.join(cwd, "strong2.cpp"), "thread_local int conflict=2; int f(){return conflict;}\n");
        unit("strong1.cpp", "strong1.o");
        unit("strong2.cpp", "strong2.o", ["-flto"]);
        const result = spawnSync(compiler, ["-flto", "strong1.o", "strong2.o", "-o", "strong.exe"], {cwd, env, encoding: "utf8"});
        if (result.error) throw result.error;
        if (result.status !== 1 || !/multiple definition of .conflict/.test(result.stderr)) {
            throw new Error("Expected duplicate TLS definition for conflict: " + result.stderr);
        }
        cases.push("reject-strong-tls-duplicate");
    }
    return cases;
}
