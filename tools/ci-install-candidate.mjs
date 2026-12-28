// Run the normal installer against the downloaded draft, not the latest public release.
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {createReadStream, readFileSync} from "node:fs";
import path from "node:path";
import {Readable} from "node:stream";
import {fileURLToPath} from "node:url";

const assets = process.env.QUAL_ASSETS;
const profile = process.env.QUAL_PROFILE;
const repository = "move-engine/move-toolchains";
const draft = JSON.parse(readFileSync(path.join(assets, "draft.json"), "utf8"));
const tag = JSON.parse(readFileSync("toolchains.json", "utf8")).release.tag;
assert.equal(draft.tag_name, tag);

if (path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    const env = {
        ...process.env,
        MOVE_TOOLCHAINS_RELEASE_REPOSITORY: repository,
        MOVE_TOOLCHAINS_LOCAL_ROOT: path.resolve(".local/set"),
    };
    function check(args, expected) {
        const result = spawnSync(process.execPath, args, {encoding: "utf8", env});
        if (result.error) throw result.error;
        process.stdout.write(result.stdout);
        process.stderr.write(result.stderr);
        assert.equal(result.status, 0);
        for (const text of expected) assert.ok(result.stdout.includes(text), `missing ${text}`);
    }
    const install = ["--import", import.meta.url, "toolchains.mjs", "download", "toolchain", "--tag", tag];
    check(install, [`installed atomic toolchain set move-toolchain-set-${profile}:`]);
    check(["toolchains.mjs", "status"], ["GCC: 16.2.0", "clangd: clangd version"]);
    check(install, [`reused qualified toolchain set move-toolchain-set-${profile}:`]);
} else {
    // Only redirect the transport. The installer verifies digests, receipts and trees.
    const endpoint = `https://api.github.com/repos/${repository}/releases/tags/${tag}`;
    globalThis.fetch = async (url) => {
        if (url === endpoint) return Response.json(draft);
        const asset = draft.assets.find(entry => entry.browser_download_url === url);
        assert.ok(asset && /^[\w][\w.-]+$/.test(asset.name), `unexpected request: ${url}`);
        const file = createReadStream(path.join(assets, asset.name));
        return new Response(Readable.toWeb(file));
    };
}
