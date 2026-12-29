import assert from "node:assert/strict";
import test from "node:test";
import {checkRejection} from "../tools/ci-gcc-abi.mjs";

const decoderError = "abi_empty: error: failed to read compiled module cluster 1: Bad file data";
for (const [writer, reader] of [["16.2", "16.102"], ["16.102", "16.2"]]) {
    test(`only count a version rejection before decode: ${writer} -> ${reader}`, () => {
        const error = `abi_empty: error: compiled module is version ${writer}`;
        const note = `abi_empty: note: compiler is version ${reader}`;
        const diagnostic = `${error}\r\n${note}`;
        const reject = (stderr, status = 1, object = false) => checkRejection({status, stderr}, object, writer, reader);
        reject(diagnostic);
        reject(`${diagnostic}\n${decoderError}`);
        for (const stderr of [decoderError, `${decoderError}\n${diagnostic}`, error, note,
            `${error}0\n${note}`, `${error}\nabi_empty: note: compiler is version ${writer}`,
            diagnostic.replace("error:", "warning:")]) {
            assert.throws(() => reject(stderr), /before decoding/);
        }
        for (const status of [0, 2, 139, null]) {
            assert.throws(() => reject(diagnostic, status), /before decoding/);
        }
        assert.throws(() => reject(`${diagnostic}\ncc1plus: internal compiler error: Aborted`), /before decoding/);
        assert.throws(() => reject(diagnostic, 1, true), /before decoding/);
    });
}
