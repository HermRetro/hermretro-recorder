// Build the default adapter twice, then verify the executable extracted from the release zip.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFile, lstat, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "./build.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const version = (await readFile(path.join(root, "VERSION"), "utf8")).trim();
assert.match(version, /^\d+\.\d+\.\d+$/);
const name = "hermretro-recorder";
const archive = `${name}-${version}-macos-universal.zip`;
const output = path.join(root, "build", version);
const scratch = await mkdtemp(path.join(os.tmpdir(), "recorder-package-"));
const digest = async (file) => createHash("sha256").update(await readFile(file)).digest("hex");

try {
  const first = await build(path.join(scratch, "first"), true, "hardware");
  const second = await build(path.join(scratch, "second"), true, "hardware");
  assert.equal(first.sha256, second.sha256, "Universal builds differ");
  const zip = path.join(scratch, archive);
  await copyFile(first.executable, path.join(scratch, name));
  const licenses = ["LICENSE", "ENGINE-LICENSE"];
  for (const file of licenses) await copyFile(path.join(root, file), path.join(scratch, file));
  execFileSync("/usr/bin/zip", ["-Xjq", zip, name, ...licenses], { cwd: scratch });
  const unpacked = path.join(scratch, "unpacked");
  execFileSync("/usr/bin/unzip", ["-q", zip, "-d", unpacked]);
  const binary = path.join(unpacked, name);
  for (const file of licenses) assert.equal(await digest(path.join(unpacked, file)), await digest(path.join(root, file)));
  const info = await lstat(binary);
  assert.ok(info.isFile() && info.nlink === 1 && info.size > 0 && info.size <= 16 * 1024 * 1024);
  assert.ok((info.mode & 0o111) && !(info.mode & 0o022), "Unsafe recorder permissions");
  assert.equal(await digest(binary), first.sha256);
  const identity = execFileSync(binary, ["--version"], { encoding: "utf8", timeout: 5000 });
  assert.equal(identity.trim(), `${name} ${version} (protocol 1)`);
  const sha256 = await digest(zip);
  const metadata = { name, version, protocolVersion: 1, architectures: ["arm64", "x86_64"],
    minimumMacOS: "13.0", archive, sha256, executableSHA256: first.sha256 };
  await mkdir(path.dirname(output), { recursive: true });
  await mkdir(output);
  await copyFile(zip, path.join(output, archive));
  await writeFile(path.join(output, "release.json"), JSON.stringify(metadata, null, 2) + "\n");
  await writeFile(path.join(output, "checksums.txt"), `${sha256}  ${archive}\n`);
  console.log(identity.trim(), output, sha256);
} finally {
  await rm(scratch, { recursive: true, force: true });
}
