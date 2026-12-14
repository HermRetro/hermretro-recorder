import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp, readdir, rename, rm, symlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { promisify } from "node:util";
import { benchmark, cases, compare } from "../tools/benchmark.mjs";
import { build } from "../tools/build.mjs";
import { inspectMovie } from "./inspect-movie.mjs";
import { withMovies } from "../tools/movies.mjs";

test("benchmark matrix covers both input sizes and the ten-minute bitrate budget", () => {
  const matrix = cases("suite");
  assert.equal(matrix.length, 24);
  assert.equal(new Set(matrix.map(([scene]) => scene)).size, 8);
  for (const scene of new Set(matrix.map(([name]) => name))) {
    const formats = matrix.filter(([name]) => scene === name).map(([, width, format]) => [width, format]);
    assert.deepEqual(formats, [[160, "bgra"], [320, "bgra"], [320, "2vuy"]]);
  }
  assert.deepEqual(cases("endurance"), [["mixed", 320, "2vuy", 600]]);
  assert.throws(() => cases("hardware"));
});

test("the fixed encoder comparison cannot take profile overrides", async () => {
  await assert.rejects(benchmark("encoders", assert.fail, ["120"]), /without options/);
  await assert.rejects(benchmark("profile", assert.fail, ["--encoders"]), /without options/);
});

test("size and fidelity deltas require matching complete recordings", () => {
  const base = {
    renderer: "coreImage", inputSHA256: "a".repeat(64), decodedFrames: 2, frameBytes: [50, 30],
    droppedVideoSamples: 0, droppedAudioSamples: 0, bytes: 100,
    decoded: { rgbRMSE: 8, edgeRMSE: 9, worstFrameRMSE: 10 },
  };
  const candidate = { ...base, renderer: "integer", bytes: 80, decoded: { ...base.decoded, edgeRMSE: 7 } };
  assert.deepEqual(compare([base, candidate, { ...candidate, bytes: 70 }, base]), [{
    renderer: "integer", sizeChangePercent: -25, rgbErrorChange: 0, edgeErrorChange: -2, worstFrameErrorChange: 0,
  }]);
  for (const change of [{ inputSHA256: "b".repeat(64) }, { droppedAudioSamples: 1 }, { frameBytes: [30] }]) {
    assert.throws(() => compare([base, { ...candidate, ...change }]));
  }
  assert.throws(() => compare([base, candidate, candidate]));
});

test("integer scaling preserves pixels and padding and verification cleans up its movie", { skip: process.platform !== "darwin" }, async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "hr-scaler-"));
  try {
    const { executable } = await build(path.join(root, "build"), false, "benchmark");
    const run = promisify(execFile);
    const link = path.join(root, "link");
    await symlink(root, link);
    for (const folder of [undefined, "relative", link, executable, path.join(root, "missing")]) {
      await assert.rejects(run(executable, ["--verify"], {
        env: { TMPDIR: root, HERMRETRO_MOVIE_DIR: folder }, timeout: 20000,
      }), /MOVIE_DIRECTORY/);
    }
    await withMovies(root, async (env) => {
      const result = await inspectMovie(executable, ["--verify"], env);
      assert.deepEqual(result.exit, [0, null], result.errors);
      assert.deepEqual(await readdir(env.HERMRETRO_MOVIE_DIR), []);
    });
    // Move the finished file out of Swift's way. A failed unlink must fail verification.
    await withMovies(root, async (env) => {
      const result = await inspectMovie(executable, ["--verify"], env, null,
        (_, movie) => rename(movie, movie + ".moved"));
      assert.deepEqual(result.exit, [1, null]);
      assert.match(result.errors, /MOVIE_CLEANUP/);
    });
    assert.deepEqual((await readdir(root)).sort(), ["build", "link"]);
    await assert.rejects(run(executable, ["mixed", "320", "2vuy", "601", "integer"], { timeout: 5000 }), { code: 2 });
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
