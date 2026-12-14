import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test, { after, before } from "node:test";
import { build } from "../tools/build.mjs";
import { inspectMovie } from "./inspect-movie.mjs";
import { withArchive, withMovies } from "../tools/movies.mjs";

test("the raw descriptor has no name even when replay fails", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "hr-replay-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  let handle;
  await assert.rejects(withArchive(root, async (file) => {
    handle = file;
    assert.equal((await file.stat()).nlink, 0);
    assert.deepEqual(await readdir(root), []);
    throw Error("fixture failure");
  }), /fixture failure/);
  assert.equal(handle.fd, -1);
});

test("movie cleanup after a child timeout preserves sibling evidence and allows retry", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "hr-movies-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const evidence = path.join(root, "recording.mp4");
  await writeFile(evidence, "retained");
  await assert.rejects(withMovies(root, async (env) => {
    await writeFile(path.join(env.HERMRETRO_MOVIE_DIR, "partial.mp4"), "partial");
    execFileSync(process.execPath, ["-e", "require('node:fs').watch('.', () => {})"], {
      cwd: env.HERMRETRO_MOVIE_DIR, timeout: 200,
    });
  }), { code: "ETIMEDOUT" });
  assert.deepEqual(await readdir(root), ["recording.mp4"]);
  await withMovies(root, async (env) => {
    assert.deepEqual(await readdir(env.HERMRETRO_MOVIE_DIR), []);
  });
  assert.equal(await readFile(evidence, "utf8"), "retained");
});

// Compile once. Each comparison gets its own anonymous archive and test deadline.
// The reference is generated independently so either test can also run alone.
const macOnly = { skip: process.platform !== "darwin" };
let root, executable, tuned;

function invoke(file, args, timeout = 30000) {
  return withMovies(root, async (env) => {
    try {
      return execFileSync(executable, args, {
        stdio: ["ignore", "pipe", "pipe", file.fd], env: { ...env, PATH: "/usr/bin:/bin" },
        timeout,
      });
    } finally {
      assert.deepEqual(await readdir(env.HERMRETRO_MOVIE_DIR), []);
    }
  });
}

before(async () => {
  if (macOnly.skip) return;
  root = await mkdtemp(path.join(os.tmpdir(), "hr-offline-"));
  executable = (await build(path.join(root, "offline"), false, "replay")).executable;
  tuned = await withArchive(root, async (file) => {
    await invoke(file, ["--fixture"]);
    return JSON.parse(await invoke(file, ["12", "1000", "60", "4000000", "auto"]));
  });
});

after(async () => {
  if (root) await rm(root, { recursive: true, force: true });
});

test("offline comparison preserves irregular timestamps and rejects a short archive",
  macOnly, async () => {
    await withArchive(root, async (file) => {
      const run = (...args) => invoke(file, args);
      await run("--fixture");
      await assert.rejects(run("12", "1000", "31", "8000000", "auto"), /Replay failed/);
      await assert.rejects(run("12", "1000", "60", "0", "auto"), /Replay failed/);
      await assert.rejects(run("12", "1000", "60", "8000000", "other"), /Replay failed/);
      await assert.rejects(run("12", "1000", "60", "8000000", "auto", "bad"), /Replay failed/);
      await assert.rejects(run("12", "1000", "60", "3000000", "auto", "--encoders"), /Replay failed/);
      // Make the final packed pair ambiguous. Accelerate must reject fallback
      // after encoding, remove both movies and permit a clean retry on the same fd.
      const last = (await file.stat()).size - 1;
      const luma = Buffer.alloc(1);
      await file.read(luma, 0, 1, last);
      await file.write(Buffer.from([luma[0] ^ 1]), 0, 1, last);
      await assert.rejects(run("12", "1000"), /ACCELERATE_COVERAGE.*Accelerated 11, fallback 1/);
      await assert.rejects(run("12", "1000", "--encoders"), /ACCELERATE_COVERAGE/);
      assert.deepEqual(await readdir(root), ["offline"]);
      await file.write(luma, 0, 1, last);
      await withMovies(root, async (env) => {
        const result = await inspectMovie(executable, ["12", "1000"], env, file, (child) => {
          assert.deepEqual(child.spawnargs, [executable, "12", "1000"]);
          child.kill("SIGKILL");
        });
        assert.deepEqual(result.exit, [null, "SIGKILL"]);
        assert.equal((await readdir(env.HERMRETRO_MOVIE_DIR)).length, 1);
      });
      assert.deepEqual(await readdir(root), ["offline"]);
      const result = JSON.parse(await run("12", "1000"));
      assert.equal(result.profile, undefined);
      for (const trial of [result.accelerate, result.coreImage]) {
        assert.equal(trial.frameBytes.length, 12);
        assert.deepEqual(trial.sampleIndices, [0, 5, 11]);
        assert.equal(trial.sampled, trial.sampleIndices.length);
        assert.ok(trial.encodeResources.wallMs > 0);
        assert.equal(trial.seek, undefined);
        const { sync, nonSync } = trial.frameClasses;
        assert.equal(sync.frames, trial.keyframes.length);
        assert.equal(sync.frames + nonSync.frames, 12);
        assert.equal(sync.videoBytes, trial.keyframes.reduce((sum, i) => sum + trial.frameBytes[i], 0));
        assert.equal(sync.videoBytes + nonSync.videoBytes, trial.videoBytes);
        assert.equal(sync.sampled, trial.sampleIndices.filter((i) => trial.keyframes.includes(i)).length);
        assert.equal(sync.sampled + nonSync.sampled, trial.sampled);
        for (const group of [sync, nonSync]) {
          assert.equal(Boolean(group.decoded), group.sampled > 0);
          assert.equal(Boolean(group.rendered), group.sampled > 0);
        }
        assert.equal(trial.scenes.scroll.frames, 5);
        assert.equal(trial.scenes.game.frames, 7);
        assert.equal(trial.keyframes[0], 0);
        assert.ok(trial.keyframes.every((i) => i >= 0 && i < 12));
        const { scroll, game } = trial.scenes;
        const expected = (scroll.decoded.rgbRMSE ** 2 * scroll.sampled + game.decoded.rgbRMSE ** 2 * game.sampled);
        assert.ok(Math.abs(trial.decoded.rgbRMSE ** 2 * trial.sampled - expected) < 1e-6);
        assert.equal(trial.decoded.differentPixels, scroll.decoded.differentPixels + game.decoded.differentPixels);
        const peak = trial.decoded.peakLocation;
        assert.equal(peak.renderDelta + peak.decodeDelta, peak.delta);
        assert.ok(Math.abs(peak.renderDelta) <= trial.rendered.maxChannelError);
        assert.equal(Math.abs(peak.delta), trial.decoded.maxChannelError);
        assert.ok(peak.x >= 0 && peak.x < 2560 && peak.y >= 0 && peak.y < 2304);
        assert.ok(["R", "G", "B"].includes(peak.channel));
        assert.deepEqual(peak, (peak.frame < 5 ? scroll : game).decoded.peakLocation);
        assert.ok(trial.maxTimestampErrorMs < 0.01);
        assert.equal(trial.videoBytes, trial.frameBytes.reduce((a, b) => a + b));
      }
      assert.equal(result.accelerate.acceleratedFrames, 12);
      assert.equal(result.accelerate.fallbackFrames, 0);
      assert.deepEqual(tuned.profile, { maxKeyFrameInterval: 60, bitrate: 4000000, requireHardware: false });
      assert.equal(tuned.inputSHA256, result.inputSHA256);
      assert.equal(tuned.accelerate.sampleSHA256, result.accelerate.sampleSHA256);
      for (const name of ["accelerate", "coreImage"]) {
        const { seek, sampleIndices, rendered } = tuned[name];
        assert.deepEqual(sampleIndices, result[name].sampleIndices);
        assert.deepEqual(rendered, result[name].rendered);
        assert.deepEqual(seek.indices, tuned.coreImage.seek.indices);
        assert.equal(new Set(seek.indices).size, 11);
        assert.equal(seek.latencyMs.count, 11);
        assert.ok(seek.delaysMs.every((ms) => ms > 0));
      }
      const planar = JSON.parse(await run("12", "1000", "60", "4000000", "auto", "high-nv12"));
      assert.equal(planar.variant, "high-nv12");
      assert.equal(planar.inputSHA256, result.inputSHA256);
      for (const name of ["accelerate", "coreImage"]) {
        const trial = planar[name];
        assert.equal(trial.profileIdc, 100);
        assert.equal(trial.nv12CheckedFrames, 3);
        assert.equal(result[name].nv12CheckedFrames, 0);
        assert.deepEqual(trial.rendered, result[name].rendered);
        const end = [...trial.keyframes.slice(1), trial.frameBytes.length];
        assert.equal(trial.maxKeyframeGap, Math.max(...end.map((next, i) => next - trial.keyframes[i])));
      }
      await file.truncate(last);
      await assert.rejects(run("12", "1000"), /Replay failed/);
    });
    assert.deepEqual(await readdir(root), ["offline"]);
  });

test("all six encoder trials preserve the reference pixels, timestamps and seek targets",
  macOnly, async () => {
    await withArchive(root, async (file) => {
      const run = (...args) => invoke(file, args);
      await run("--fixture");
      // Six sequential encodes, decodes and seek checks exceed 60 s on Intel CI.
      const sweep = JSON.parse(await invoke(file, ["12", "1000", "--encoders"], 100000));
      assert.equal(sweep.source, "archive");
      assert.equal(sweep.inputSHA256, tuned.inputSHA256);
      const rates = [1482612, 3000000, 8000000];
      assert.deepEqual(sweep.trials.map((row) => [row.codec, row.targetBitrate]),
        rates.flatMap((rate) => [["h264", rate], ["hevc", rate]]));
      for (const row of sweep.trials) {
        assert.equal(row.frameBytes.length, 12);
        assert.equal(row.acceleratedFrames, 12);
        assert.equal(row.fallbackFrames, 0);
        assert.deepEqual(row.sampleIndices, [0, 5, 11]);
        assert.equal(row.sampleSHA256, tuned.accelerate.sampleSHA256);
        assert.match(row.sampleSHA256, /^[a-f0-9]{64}$/);
        assert.equal(row.videoBytes, row.frameBytes.reduce((a, b) => a + b));
        assert.equal(row.videoBytes, row.scenes.game.videoBytes + row.scenes.scroll.videoBytes);
        assert.equal(row.videoBytes, row.frameClasses.sync.videoBytes + row.frameClasses.nonSync.videoBytes);
        assert.ok(row.fileBytes > row.videoBytes);
        assert.ok(Math.abs(row.durationSeconds - 13 / 60) < 0.002);
        assert.equal(row.videoBitrate, row.videoBytes * 8 / row.durationSeconds);
        assert.ok(row.maxTimestampErrorMs < 0.01);
        assert.ok(row.maxKeyframeGap <= 60);
        assert.equal(row.seek.indices.length, 11);
        assert.deepEqual(row.seek.indices, tuned.accelerate.seek.indices);
        assert.ok(row.decoded.edgeRMSE >= 0 && row.decoded.rgbRMSE >= 0);
        assert.equal(row.profileIdc !== undefined, row.codec === "h264");
      }
      await file.truncate((await file.stat()).size - 1);
      await assert.rejects(run("12", "1000", "--encoders"), /Replay failed/);
    });
    assert.deepEqual(await readdir(root), ["offline"]);
  });
