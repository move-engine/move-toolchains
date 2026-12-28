// Prepare public inputs on the Linux runner. Never export any checkout credentials.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdirSync, readFileSync, writeFileSync} from "node:fs";
import path from "node:path";
import {downloadExactHttpsAsset} from "../gcc-build-io.mjs";
import {lockedSignatureOrder, parseGpgKeyInventory, parseGpgvStatus,
    parseMsys2RevokedFingerprints} from "../gcc-build-trust.mjs";
import {loadGccRecipe} from "../gcc-recipe.mjs";

if (process.argv.length !== 4 || process.argv[2] !== "--accept-cost" || !path.isAbsolute(process.argv[3])) {
    throw new Error("Usage: node tools/windows/ci-inputs.mjs --accept-cost ABSOLUTE_WORK_DIRECTORY");
}
const {recipe, builderLock: {lock}} = await loadGccRecipe("recipes/gcc/windows-x86_64-ucrt64.json");
const repo = process.cwd();
mkdirSync(process.argv[3]);
process.chdir(process.argv[3]);
const run = (cmd, ...args) => execFileSync(cmd, args, {encoding: "utf8", stdio: ["ignore", "pipe", "inherit"]}).trim();
const cache = file => path.join("cache", file);
const queue = [lock.base, ...lock.packages.flatMap(pkg => [pkg, pkg.signature])];
await Promise.all(Array.from({length: 6}, async () => {
    while (queue.length) {
        const asset = queue.shift();
        await downloadExactHttpsAsset(asset, cache(asset.file), {signal: AbortSignal.timeout(300_000)});
    }
}));

// Authenticate the keyring upgrade with the base installer before using its keys.
const keys = "usr/share/pacman/keyrings";
run("7z", "x", cache(lock.base.file), `msys64/${keys}/*`);
const home = path.resolve("gnupg");
mkdirSync(home, {mode: 0o700});
const ring = path.join(home, "msys2.gpg");
function loadKeys(directory) {
    run("gpg", "--homedir", home, "--batch", "--yes", "--dearmor", "-o", ring, `${directory}/msys2.gpg`);
    const inventory = run("gpg", "--homedir", home, "--no-default-keyring", "--keyring", ring,
        "--with-colons", "--with-fingerprint", "--with-subkey-fingerprint", "--list-keys");
    return {keyInventory: parseGpgKeyInventory(inventory),
        revokedFingerprints: parseMsys2RevokedFingerprints(readFileSync(`${directory}/msys2-revoked`, "utf8")),
        verificationTime: Math.floor(Date.now() / 1000)};
}
let options = loadKeys(`msys64/${keys}`);
const verified = [];
for (const pkg of lockedSignatureOrder(lock)) {
    const status = run("gpgv", "--homedir", home, "--status-fd", "1", "--keyring", ring,
        cache(pkg.signature.file), cache(pkg.file));
    const evidence = parseGpgvStatus(status, options);
    verified.push(`${pkg.file} ${evidence.fingerprint}`);
    if (pkg.name === "msys2-keyring") {
        run("tar", "-xf", cache(pkg.file), keys);
        options = loadKeys(keys);
    }
}
writeFileSync("signatures.log", verified.join("\n") + "\n");
console.log(`Verified ${verified.length} detached package signatures`);

function fetchTree(directory, url, pin) {
    run("git", "init", "--quiet", directory);
    const git = (...args) => run("git", "-C", directory, ...args);
    git("fetch", "--quiet", "--depth=1", "--no-tags", url, pin.revision);
    assert.equal(git("rev-parse", "FETCH_HEAD"), pin.revision);
    assert.equal(git("rev-parse", "FETCH_HEAD^{tree}"), pin.tree);
    git("update-ref", "HEAD", pin.revision);
    git("read-tree", "HEAD");
    return git;
}
const msys = recipe.dependencies.find(dep => dep.id === "msys2-gcc-recipes");
const patches = fetchTree("patches", msys.source, msys);
const gcc = fetchTree("source", recipe.source.repository, recipe.source);
for (const patch of recipe.profile.patches) {
    let file = path.join(repo, patch.path);
    if (patch.sourceDependency === msys.id) {
        patches("checkout-index", "--", patch.path);
        file = path.resolve("patches", patch.path);
    }
    assert.equal(gcc("hash-object", file), patch.blob);
    gcc("apply", "--cached", "--3way", file);
}
const prepared = gcc("write-tree");
assert.equal(prepared, recipe.profile.phases[3].operations[0].expectedTree);
console.log(`Prepared GCC ${recipe.source.revision}, tree ${prepared}`);
run("tar", "-cf", "windows-inputs.tar", "source/.git", "cache", "signatures.log");
