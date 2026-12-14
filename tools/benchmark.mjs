// Generated input only. Never link the device adapter or invoke the installed helper.
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { build } from "./build.mjs";
import { withArchive, withMovies } from "./movies.mjs";

const scenes = ["title", "scroll", "sprites", "menu", "palette", "transitions", "particles", "noise"];
const run = promisify(execFile);

export function cases(mode) {
  if (mode === "smoke") return [["menu", 160, "bgra", 1], ["scroll", 320, "2vuy", 1]];
  if (mode === "endurance") return [["mixed", 320, "2vuy", 600]];
  if (mode === "suite") return scenes.flatMap((scene) => [
    [scene, 160, "bgra", 2], [scene, 320, "bgra", 2], [scene, 320, "2vuy", 2],
  ]);
  throw Error("Choose smoke, suite, endurance, profile or encoders.");
}

// Compare the means of the repeats. A negative delta is smaller or lower error.
// Keep individual results for checking variance, frame sizes and worst cases.
export function compare(reports) {
  const groups = Map.groupBy(reports, (result) => result.renderer);
  const mean = (group, value) => group.reduce((sum, result) => sum + value(result), 0) / group.length;
  const reference = groups.get("coreImage");
  assert.ok(reference?.length);
  for (const report of reports) {
    assert.match(report.inputSHA256, /^[0-9a-f]{64}$/);
    assert.equal(report.inputSHA256, reference[0].inputSHA256);
    assert.equal(report.decodedFrames, reference[0].decodedFrames);
    assert.equal(report.frameBytes.length, report.decodedFrames);
    assert.equal(report.droppedVideoSamples + report.droppedAudioSamples, 0);
  }
  const changes = [];
  for (const [renderer, trials] of groups) {
    if (renderer === "coreImage") continue;
    assert.equal(trials.length, reference.length);
    const delta = (value) => mean(trials, value) - mean(reference, value);
    const bytes = (row) => row.bytes;
    changes.push({
      renderer,
      sizeChangePercent: 100 * delta(bytes) / mean(reference, bytes),
      rgbErrorChange: delta((row) => row.decoded.rgbRMSE),
      edgeErrorChange: delta((row) => row.decoded.edgeRMSE),
      worstFrameErrorChange: delta((row) => row.decoded.worstFrameRMSE),
    });
  }
  return changes;
}

// Reuse the same anonymous descriptor and offline target as matched replay.
// A fresh process per profile isolates counters and bounds the trial lifetime.
async function profile(root, options, encoders) {
  const { executable } = await build(path.join(root, "build"), false, "replay");
  return withArchive(root, (file) => withMovies(root, (movieEnv) => {
    const output = execFileSync(executable, ["--mixed", ...(encoders ? ["--encoders"] : options)], {
      stdio: ["ignore", "pipe", "inherit", file.fd], env: { ...movieEnv, PATH: "/usr/bin:/bin" },
      timeout: encoders ? 600000 : 180000, maxBuffer: 1024 * 1024,
    });
    return JSON.parse(output);
  }));
}

export async function benchmark(mode, emit, options = []) {
  const encoders = mode === "encoders";
  const offline = mode === "profile" || encoders;
  if ((encoders && options.length) || options.includes("--encoders")) throw Error("Use encoders without options.");
  const plan = offline ? [] : cases(mode);
  if (process.platform !== "darwin") throw Error("The recording benchmark requires macOS and Xcode.");
  const root = await mkdtemp(path.join(os.tmpdir(), "hr-pixel-bench-"));
  try {
    if (offline) return emit(await profile(root, options, encoders));
    const { executable } = await build(path.join(root, "build"), false, "benchmark");
    for (const [scene, width, format, seconds] of plan) {
      const names = ["coreImage", "integer"];
      if (format === "2vuy") names.push("vImage");
      const reports = [];
      const order = mode === "suite" ? [...names, ...names.toReversed()] : names;
      for (const renderer of order) {
        const folder = await mkdtemp(path.join(root, "trial-"));
        try {
          const { stdout } = await run(executable, [scene, width, format, seconds, renderer].map(String), {
            env: { ...process.env, TMPDIR: folder }, timeout: 60000 + seconds * 10000, maxBuffer: 2 ** 21,
          });
          const result = JSON.parse(stdout);
          assert.equal(result.decodedFrames, seconds * 60);
          reports.push({ renderer, ...result });
        } finally {
          await rm(folder, { recursive: true, force: true });
        }
      }
      emit({ scene, width, format, seconds, changes: compare(reports), reports });
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  await benchmark(process.argv[2] ?? "smoke", (result) => console.log(JSON.stringify(result)), process.argv.slice(3));
}
