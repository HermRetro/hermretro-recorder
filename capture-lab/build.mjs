// node --import ./.hermretro/tests/engine/register.mjs capture-lab/build.mjs TOOLCHAIN_ROOT
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { copyFile, cp, mkdir, mkdtemp, readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { buildCGame } from "../.hermretro/engine/src/build/c-build.js";
import { decodeTimingCounter } from "../.hermretro/engine/src/device-capture/native-timing-diagnostics.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const ref = JSON.parse(await readFile(path.join(here, "reference.json")));
const toolchainRoot = path.resolve(process.argv[2]);
const notes = path.resolve(here, "../notes");
await mkdir(notes, { recursive: true });
const projectRoot = await mkdtemp(path.join(notes, "capture-lab-"));
const projectPath = path.join(projectRoot, "gbdk.json");
await copyFile(path.join(here, "gbdk.json"), projectPath);
await cp(path.join(here, "src"), path.join(projectRoot, "src"), { recursive: true });
const { result } = await buildCGame({ projectRoot, projectPath }, { toolchainRoot });
assert.ok(result.success, result.stderr);
const python = path.join(toolchainRoot, ".local/pyboy-venv/bin/python");
const { stdout } = await promisify(execFile)(python, [
  "-I", path.join(here, "verify.py"), result.outputPath, JSON.stringify(ref.paletteRGB5),
], { encoding: "buffer", timeout: 60000, maxBuffer: 4 * 1024 * 1024 });

const pixels = new Uint8ClampedArray(160 * 144 * 4).fill(255);
let offset = 0, previous;
for (let i = 0; i < ref.ticksPerScene * ref.scenes.length + 2; i++) {
  for (const [left, top, width] of [[64, 32, 32], [16, 64, 128]]) {
    for (let y = top; y < top + 8; y++) {
      for (let x = left; x < left + width; x++) {
        const pos = (160 * y + x) * 4;
        pixels.fill(stdout[offset++], pos, pos + 3);
      }
    }
  }
  const value = decodeTimingCounter(pixels, 160, 144);
  assert.notEqual(value, null, "Unreadable timing frame " + i);
  if (i) assert.equal(value, (previous + 1) & 65535);
  previous = value;
}
assert.equal(offset, stdout.length);
console.log("Verified Capture Lab", result.outputPath);
