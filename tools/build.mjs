import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFile, mkdir, readFile, readdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const fixture = fileURLToPath(new URL("../tests/synthetic/", import.meta.url));
const src = fileURLToPath(new URL("../src/core/", import.meta.url));
const run = promisify(execFile);

export async function build(folder, universal, target = "synthetic") {
  await mkdir(folder);
  const sources = (await readdir(src)).filter((file) => file.endsWith(".swift")).sort();
  for (const file of sources) await copyFile(path.join(src, file), path.join(folder, file));
  const synthetic = target === "synthetic" || target === "acceleratedSynthetic";
  const accelerated = target === "accelerated" || target === "acceleratedSynthetic";
  const flags = synthetic ? ["-D", "SYNTHETIC_CAPTURE"] : [];
  const hardware = path.resolve(src, "../hardware");
  const record = target === "recordReplay";
  const replay = target === "replay";
  if (accelerated) flags.push("-D", "ACCELERATED_CAPTURE");
  if (record) flags.push("-D", "RECORD_REPLAY");
  if (replay) flags.push("-D", "OFFLINE_REPLAY");
  if (target === "hardware" || target === "accelerated" || record) {
    const version = (await readFile(new URL("../VERSION", import.meta.url), "utf8")).trim();
    assert.match(version, /^\d+\.\d+\.\d+$/);
    await writeFile(path.join(folder, "Version.swift"), `let recorderVersion = "${version}"\n`);
    sources.push("Version.swift");
    await copyFile(path.join(hardware, "Info.plist"), path.join(folder, "Info.plist"));
    flags.push(...["-sectcreate", "__TEXT", "__info_plist", "Info.plist"].flatMap((arg) => ["-Xlinker", arg]));
  }
  const bench = path.resolve(fixture, "../benchmark");
  const offline = path.resolve(fixture, "../replay");
  const entry = synthetic ? fixture : target === "benchmark" ? bench : replay ? offline : hardware;
  if (!synthetic && !record && !replay && !["hardware", "accelerated", "benchmark"].includes(target)) {
    throw Error("Unknown capture target.");
  }
  async function add(folderFrom, names) {
    for (const name of names) {
      await copyFile(path.join(folderFrom, name), path.join(folder, name));
      sources.push(name);
    }
  }
  if (accelerated || record || replay || entry === bench) {
    await add(path.resolve(src, "../accelerated"), ["AccelerateRenderer.swift", "CaptureColor.swift", "PixelBuffers.swift"]);
  }
  if (record) await add(offline, ["Archive.swift"]);
  if (replay) await add(bench, ["RecordingScenes.swift", "PixelFidelity.swift", "TrackReader.swift", "Measurements.swift", "TemporaryMovie.swift"]);
  if (target === "acceleratedSynthetic") await add(bench, ["RecordingScenes.swift"]);
  if (entry === bench) await add(fixture, ["Tone.swift"]);
  await add(entry, (await readdir(entry)).sort().filter((file) => file.endsWith(".swift") && file !== "Decode.swift"));
  const host = process.arch === "arm64" ? "arm64" : "x86_64";
  const architectures = universal ? ["arm64", "x86_64"] : [host];
  const executable = path.join(folder, "capture");
  for (const arch of architectures) {
    await run("xcrun", [
      "swiftc", "-O", "-whole-module-optimization", "-module-name", "Capture",
      "-target", arch + "-apple-macosx13.0", ...sources, ...flags, "-o", universal ? arch : "capture",
    ], { cwd: folder, timeout: 90000 });
  }
  if (universal) {
    await run("xcrun", ["lipo", "-create", ...architectures, "-output", "capture"], { cwd: folder });
    const { stdout } = await run("xcrun", ["lipo", "-archs", executable]);
    assert.deepEqual(stdout.trim().split(/\s+/).sort(), architectures);
  }
  const sha256 = createHash("sha256").update(await readFile(executable)).digest("hex");
  return { executable, sha256 };
}

export async function inspector(folder) {
  const executable = path.join(folder, "inspect");
  const source = fileURLToPath(new URL("./InspectCapture.swift", import.meta.url));
  const sync = path.join(fixture, "../replay/LabSync.swift");
  const reader = path.join(fixture, "../benchmark/TrackReader.swift");
  const arch = process.arch === "arm64" ? "arm64" : "x86_64";
  await run("xcrun", ["swiftc", "-target", arch + "-apple-macosx13.0", "-parse-as-library", "-O", source, sync, reader, "-o", executable],
    { timeout: 90000 });
  return async (filename, mode, signal) => {
    const { stdout } = await run(executable, [filename, mode], { timeout: 180000, maxBuffer: 65536, signal });
    return JSON.parse(stdout);
  };
}

export async function decoder(folder) {
  const executable = path.join(folder, "decode");
  await run("xcrun", ["swiftc", "-target", (process.arch === "arm64" ? "arm64" : "x86_64") + "-apple-macosx13.0", "-parse-as-library", path.join(fixture, "Decode.swift"), "-o", executable],
    { timeout: 90000 });
  return (filename, count, audio = false) =>
    run(executable, [filename, String(count), audio ? "audio" : "silent"], { timeout: 15000 });
}
