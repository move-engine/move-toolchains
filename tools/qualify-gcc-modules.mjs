import {execFileSync, spawnSync} from "node:child_process";
import {copyFile, mkdir} from "node:fs/promises";
import path from "node:path";

const reflection = ["-std=c++26", "-freflection"];
const providerParts = ["a.C", "b.C", "c.C", "d.C", "e.C", "f.C"];
const groups = [
    ["reflect-2", reflection, ["a.H", "b.C", "c.C"]],
    ["reflect-3", reflection, ["a.H", "b.C", "c.C"]],
    ["reflect-4", reflection, ["a.C", "b.C"]],
    ["reflect-5", reflection, ["a.C", "b.C", "c.C", "d.C"]],
    ["merge-bindings-1", ["-std=c++20"], ["a.C", "b.C", "c.C"]],
    ["pr125302", ["-std=c++20"], providerParts],
    ["pr125302_part", ["-std=c++20"], providerParts],
];

export async function qualifyGccModules(install, source, scratch, environment) {
    const directory = path.join(source, "gcc", "testsuite", "g++.dg", "modules");
    const compiler = path.join(install, "bin", process.platform === "win32" ? "g++.exe" : "g++");
    const env = {...environment, LC_ALL: "C"};
    const cases = [];
    for (const [group, flags, parts] of groups) {
        // Different groups export modules with the same names.
        const cwd = path.join(scratch, group);
        await mkdir(cwd);
        if (group === "pr125302" || group === "pr125302_part") {
            await copyFile(path.join(directory, "pr125302.h"), path.join(cwd, "pr125302.h"));
        }
        for (const part of parts) {
            const name = `${group}_${part}`;
            await copyFile(path.join(directory, name), path.join(cwd, name));
            const mode = part.endsWith(".H")
                ? ["-fmodule-header", "-x", "c++-header"]
                : ["-Wno-global-module", "-c"];
            const result = spawnSync(compiler, [...flags, "-fmodules", ...mode, name],
                {cwd, env, encoding: "utf8"});
            if (result.error) throw result.error;
            if (name === "merge-bindings-1_c.C") {
                if (result.status !== 1 || /internal compiler error|recursive lazy load/.test(result.stderr) ||
                    !/error: conflicting argument types for imported declaration .*X<S>::get.*\[2\]/.test(result.stderr) ||
                    !/note: existing declaration .*X<S>::get.*\[1\]/.test(result.stderr)) {
                    throw new Error(`${name}: expected both conflicting signatures\n${result.stderr}`);
                }
            } else if (result.status !== 0) {
                throw new Error(`${name}: compilation failed\n${result.stderr}`);
            }
        }
        cases.push(`gcc-${group}`);
    }
    // Import success alone cannot detect a calling convention mismatch.
    for (const group of ["abi-empty-1", "abi-empty-2", "vla-1", "vla-2"]) {
        const cwd = path.join(scratch, group);
        await mkdir(cwd);
        const flags = ["-std=c++26", "-fmodules", "-O2"];
        const input = part => path.join(directory, `${group}_${part}.C`);
        const app = path.join(cwd, process.platform === "win32" ? "test.exe" : "test");
        execFileSync(compiler, [...flags, "-c", input("a"), "-o", "producer.o"], {cwd, env});
        execFileSync(compiler, [...flags, input("b"), "producer.o", "-o", app], {cwd, env});
        execFileSync(app, [], {cwd, env});
        cases.push(`gcc-${group}`);
    }
    return cases;
}
