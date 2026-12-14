import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { EventEmitter, once } from "node:events";
import { mkdtemp, readFile, realpath, rm, watch } from "node:fs/promises";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { NativeHelperProcess } from "../.hermretro/engine/src/device-capture/native-helper.js";
import { NativeCaptureFiles } from "../.hermretro/engine/src/device-capture/native-files.js";
import {
  nativeClockSchema, nativeFatalSchema, nativeFrameReleaseSchema, nativeImageSchema, nativeInventorySchema, nativeStatusSchema,
} from "../.hermretro/engine/src/device-capture/native-protocol.js";
import { readImage } from "../.hermretro/engine/src/device/native-capture-frames.js";
import { call, captureService, until } from "../.hermretro/tests/engine/native-capture-fixture.mjs";
import { sha256 } from "../.hermretro/tests/engine/native-capture-helper.mjs";
import { durationTrial } from "../.hermretro/tools/engine/replay_capture.mjs";
import { build, decoder, inspector } from "../tools/build.mjs";

const { PNG } = createRequire(new URL("../.hermretro/tools/npm/package.json", import.meta.url))("pngjs");

async function launch(binary, helpers, scenario) {
  const bus = new EventEmitter();
  const events = [];
  function onEvent(event) {
    events.push(event);
    bus.emit(event.event, event);
  }
  const helper = scenario
    ? await NativeHelperProcess.attach(spawn(binary.executable, [scenario]), onEvent)
    : await NativeHelperProcess.launch({ ...binary, onEvent });
  helpers.push(helper);
  const files = await NativeCaptureFiles.create(helper.ready.sessionDir);
  const status = async (action, fields) => nativeStatusSchema.parse(await helper.request(action, fields));
  const next = async (name) => (await once(bus, name, { signal: AbortSignal.timeout(12000) }))[0];
  return { helper, files, status, next, events };
}

async function list(helper) {
  return nativeInventorySchema.parse(await helper.request("list"));
}

async function connect({ helper, status }, audio, inventory) {
  const selection = { videoDeviceId: inventory.videoDevices[0].deviceId };
  if (audio) selection.audioDeviceId = inventory.audioDevices[0].deviceId;
  const fields = { inventoryId: inventory.inventoryId, selection, previewFps: 60 };
  await assert.rejects(helper.request("connect", { ...fields, inventoryId: randomUUID() }));
  await assert.rejects(helper.request("connect", { ...fields, selection: { videoDeviceId: "default" } }));
  const connected = await status("connect", fields);
  assert.equal(connected.connection, "connected");
  assert.equal(connected.selection.audioDeviceId, selection.audioDeviceId);
  return connected;
}

// Wait for publication even if the decoder finishes before the next frame.
async function nextPreview({ files, status }, sequence) {
  const updates = watch(files.directory, { signal: AbortSignal.timeout(4000) });
  for await (const change of updates) {
    if (!change.filename?.endsWith(".jpg")) continue;
    const current = await status("status");
    if (current.latestFrame.previewSequence > sequence) return current;
  }
  throw Error("Preview stopped");
}

async function images(session, decode) {
  const { helper, files, status } = session;
  const frame = nativeImageSchema.parse(await helper.request("live_frame"));
  const { leaseId } = frame;
  assert.ok((await status("status")).latestFrame.frameId >= frame.frameId);
  await assert.rejects(helper.request("release_frame", { leaseId: randomUUID() }));
  await assert.rejects(helper.request("live_frame"));
  await assert.rejects(helper.request("disconnect"), { code: "FRAME_LEASED" });
  await files.image(frame);
  await decode(path.join(files.directory, frame.basename), frame.frameId);
  const latest = await nextPreview(session, frame.previewSequence);
  assert.ok(latest.latestFrame.previewSequence > frame.previewSequence);
  assert.equal(latest.latestFrame.connectionId, frame.connectionId);
  assert.equal(latest.videoFormat.width, 160);
  assert.ok(latest.latestFrame.timing.encodeStartedAtMs >= latest.latestFrame.timing.callbackReceivedAtMs);
  await files.image(frame); // The leased file outlives replacement.
  const released = nativeFrameReleaseSchema.parse(await helper.request("release_frame", { leaseId }));
  assert.equal(released.leaseId, leaseId);
  await assert.rejects(helper.request("release_frame", { leaseId }));
  const shot = await readImage(session, "screenshot");
  const { data, width, height } = PNG.sync.read(shot.bytes);
  assert.deepEqual([width, height], [160, 144]);
  for (let x = 0; x < width; x++) {
    const expected = Math.floor(x / 16) === shot.metadata.frameId % 10 ? 255 : 0;
    assert.deepEqual([...data.subarray(x * 4, x * 4 + 4)], [expected, expected, expected, 255]);
  }
  const updated = await status("status");
  assert.ok(updated.latestFrame.frameId > frame.frameId);
  const preview = await readImage(session, "live_frame");
  assert.ok(preview.metadata.frameId >= updated.latestFrame.frameId);
}

// Only the generated source accepts scenario arguments. No permission API or
// device is linked into this executable.
async function interruptionChecks(binary, helpers, decode) {
  const fixture = (scenario) => launch(binary, helpers, scenario);
  const blocked = await fixture("--pending");
  const permission = blocked.status("request_permission", { media: "video" });
  await Promise.all([assert.rejects(permission, { code: "CANCELLED" }), blocked.helper.close()]);

  for (const [scenario, video, audio] of [["--gap", 60, 36], ["--video-gap", 48, 60]]) {
    const gap = await fixture(scenario);
    await connect(gap, true, await list(gap.helper));
    const expiry = gap.next("recording_finished");
    await gap.status("start_recording", { captureId: randomUUID(), durationMs: 1000 });
    const partial = (await expiry).recording;
    assert.equal(partial.state, "partial", scenario);
    assert.equal(partial.reason, "duration", scenario);
    assert.equal(partial.streamContinues, true, scenario);
    assert.deepEqual({
      video: partial.videoSamples, audio: partial.audioSamples,
      droppedVideo: partial.droppedVideoSamples, droppedAudio: partial.droppedAudioSamples,
    }, { video, audio, droppedVideo: 0, droppedAudio: 0 }, scenario);
    await gap.helper.close();
  }

  // The real duration timer expires first. A stopped input must then trip
  // the real watchdog and release both devices without an explicit disconnect.
  const stalled = await fixture("--stall");
  await connect(stalled, true, await list(stalled.helper));
  const first = stalled.next("status");
  const expiry = stalled.next("recording_finished");
  await stalled.status("start_recording", { captureId: randomUUID(), durationMs: 1000 });
  await first;
  const timeout = stalled.next("status");
  const partial = (await expiry).recording;
  assert.equal(partial.state, "partial");
  assert.equal(partial.reason, "duration");
  assert.equal(partial.videoSamples, 1);
  assert.equal(partial.audioSamples, 1);
  const released = (await timeout).status;
  assert.equal(released.connection, "disconnected");
  assert.equal(released.lastError.code, "STALLED");
  await stalled.helper.close();

  // A size stop cannot turn a missing opening audio track into a clean clip.
  const limited = await fixture("--limit-gap");
  await connect(limited, true, await list(limited.helper));
  const cutoff = limited.next("recording_finished");
  await limited.status("start_recording", { captureId: randomUUID(), durationMs: 5000 });
  const clip = (await cutoff).recording;
  assert.equal(clip.reason, "limit");
  assert.equal(clip.state, "partial");
  assert.ok(clip.bytes > 0);
  await limited.helper.close();

  await unplugAndRetry(binary, helpers, (path, frames) => decode(path, frames, false));
}

async function unplugAndRetry(binary, helpers, verify) {
  const session = await launch(binary, helpers, "--interrupt");
  const { helper, status, next, files } = session;
  await connect(session, true, await list(helper));
  const frame = nativeImageSchema.parse(await helper.request("live_frame"));
  const started = next("status");
  await status("start_recording", { captureId: randomUUID(), durationMs: 5000 });
  await started;
  const finished = next("recording_finished");
  const disconnected = next("status");
  await status("request_permission", { media: "video" }); // Simulated unplug.
  const { recording } = await finished;
  assert.equal(recording.state, "partial");
  assert.equal(recording.reason, "error");
  assert.equal(recording.devicesReleased, true);
  assert.equal(recording.streamContinues, false);
  const retained = await files.verifiedFile(recording);
  await retained.handle.close();
  assert.equal((await disconnected).status.connection, "disconnected");
  const retry = await connect(session, false, await list(helper));
  assert.notEqual(retry.latestFrame.connectionId, frame.connectionId);
  await files.image(frame);
  await helper.request("release_frame", { leaseId: frame.leaseId });
  const resumed = next("recording_finished");
  const captureId = randomUUID();
  await status("start_recording", { captureId, durationMs: 1000 });
  const recovered = (await resumed).recording;
  assert.equal(recovered.captureId, captureId);
  assert.equal(recovered.state, "complete");
  assert.equal(recovered.videoSamples, 60);
  assert.equal(recovered.audioSamples, 0);
  await helper.close();
  const saved = await files.verifiedFile(recovered);
  await saved.handle.close();
  await verify(saved.path, recovered.videoSamples);
  // Retrying and closing must not invalidate the original recovery file.
  const original = await files.verifiedFile(recording);
  await original.handle.close();
}

async function acceleratedChecks(binary, helpers, inspect) {
  await unplugAndRetry(binary, helpers, async (path, frames) => {
    const decoded = await inspect(path, "video");
    assert.equal(decoded.video.samples, frames);
    assert.equal(decoded.rec709, true);
    assert.ok(decoded.maxKeyframeGap <= 60);
  });
  const session = await launch(binary, helpers);
  const { helper, next, status, files } = session;
  for (const paired of [true, false]) {
    await connect(session, paired, await list(helper));
    const done = next("recording_finished");
    await status("start_recording", { captureId: randomUUID(), durationMs: 2000 });
    const { recording } = await done;
    assert.equal(recording.state, "complete");
    assert.equal(recording.videoSamples, 120);
    const manualDisconnect = (await status("disconnect")).connection;
    const saved = await files.verifiedFile(recording);
    await saved.handle.close();
    const decoded = await inspect(saved.path, paired ? "paired" : "video");
    assert.ok(durationTrial({ recording, file: saved.path, manualDisconnect, decoded, released: true }, 2000, paired, true));
  }
  await helper.close();

  const fallback = await launch(binary, helpers, "--fallback");
  await connect(fallback, false, await list(fallback.helper));
  const done = fallback.next("recording_finished");
  await fallback.status("start_recording", { captureId: randomUUID(), durationMs: 1000 });
  const { recording } = await done;
  assert.equal(recording.state, "partial");
  assert.equal(recording.error.code, "ACCELERATE_COVERAGE");
  await fallback.helper.close();
  const retained = await fallback.files.verifiedFile(recording);
  await retained.handle.close();
  assert.equal((await inspect(retained.path, "video")).video.samples, recording.videoSamples);
}

async function limitCheck(t, binary, decode) {
  const receipts = [];
  const { service, projectRoot } = await captureService(t, {
    platform: "darwin",
    helperFactory: (onEvent) => NativeHelperProcess.attach(spawn(binary.executable, ["--limit"]), (event) => {
      if (event.event === "recording_finished") receipts.push(event.recording);
      onEvent(event);
    }),
  });
  await service.open(projectRoot, 1);
  await service.control("list_devices");
  await service.setEnabled(true, true);
  const { inventoryId, videoDevices: [video], audioDevices: [audio] } = service.status().devices;
  const selection = { videoId: video.deviceId, videoLabel: video.label, audioId: audio.deviceId, audioLabel: audio.label };
  await service.control("connect", undefined, { inventoryId, selection });
  const { captureId } = await service.control("start_recording", 5000);
  const status = () => service.status(captureId).recording;
  await until(() => ["complete", "partial", "failed"].includes(status()?.state), "the size-limited recording");
  const { native, state, result } = status();
  assert.equal(state, "complete", JSON.stringify(status()));
  assert.equal(native.reason, "limit");
  assert.equal(native.requestedDurationMs, 5000);
  assert.ok(native.durationMs > 0 && native.durationMs < 5000);
  assert.ok(Math.abs(native.durationMs - native.videoSamples * 1000 / 60) < 1);
  assert.equal(native.streamContinues, true);
  assert.equal(native.droppedAudioSamples + native.droppedVideoSamples, 0);
  assert.ok(native.bytes >= 1024 && native.bytes <= 128 * 1024 * 1024);
  const download = await call(service, `captures/${result.id}`, { raw: true });
  assert.equal(download.status, 200);
  assert.equal(sha256(download.bytes), native.sha256);
  await decode(result.path, native.videoSamples, true);
  await service.control("close");
  assert.deepEqual(receipts, [native]);
}

const mac = { skip: process.platform !== "darwin" && "macOS system encoders required" };

test("Swift helper speaks v1 over stdio and encodes the selected synthetic stream", mac, async (t) => {
  const old = process.env.TMPDIR;
  const root = await realpath(await mkdtemp(path.join(os.tmpdir(), "hr-swift-")));
  process.env.TMPDIR = root;
  const helpers = [];
  t.after(async () => {
    if (old === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = old;
    try {
      await Promise.all(helpers.map((helper) => helper.close()));
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });
  const universal = process.env.HERMRETRO_CAPTURE_REPRO === "1";
  // Only the generated targets enter a capture session.
  const version = (await readFile(new URL("../VERSION", import.meta.url), "utf8")).trim();
  for (const target of ["hardware", "accelerated"]) {
    const hardware = await build(path.join(root, target), universal, target);
    const identity = spawnSync(hardware.executable, ["--version"], { encoding: "utf8", timeout: 5000 });
    assert.equal(identity.status, 0, identity.stderr);
    assert.equal(identity.stdout.trim(), `hermretro-recorder ${version} (protocol 1)`);
    if (universal) {
      const again = await build(path.join(root, target + "-rebuild"), true, target);
      assert.equal(again.sha256, hardware.sha256);
      t.diagnostic("Matching " + target + " build SHA-256 " + hardware.sha256);
    }
  }
  const binary = await build(path.join(root, "first"), universal);
  if (universal) {
    const second = await build(path.join(root, "second"), true);
    assert.equal(second.sha256, binary.sha256);
    t.diagnostic("Matching universal SHA-256 " + binary.sha256);
  }
  for (const input of ["x".repeat(8192), "{}", "{broken}\n"]) {
    const child = spawnSync(binary.executable, ["--stdio"], { input, encoding: "utf8", timeout: 5000 });
    assert.equal(child.status, 1);
    const [ready, fatal] = child.stdout.trim().split("\n").map((line) => JSON.parse(line));
    assert.equal(nativeFatalSchema.parse(fatal).sessionId, ready.sessionId);
  }
  const decode = await decoder(root);
  await interruptionChecks(binary, helpers, decode);
  const inspect = await inspector(root);
  await t.test("Accelerate handles packed footage and rejects fallback as qualification evidence", async () => {
    const generated = await build(path.join(root, "packed"), false, "acceleratedSynthetic");
    await acceleratedChecks(generated, helpers, inspect);
  });
  await t.test("a clean size stop publishes one downloadable, synchronized MP4", (t) => limitCheck(t, binary, decode));
  const session = await launch(binary, helpers);
  const { helper, status, events, next, files } = session;
  assert.equal((await status("permission_status")).permissions.video, "authorized");
  assert.equal((await status("request_permission", { media: "audio" })).permissions.audio, "authorized");
  nativeClockSchema.parse(await helper.request("clock"));
  await assert.rejects(helper.request("screenshot"));
  await assert.rejects(helper.request("status", { path: "unexpected" }));
  await assert.rejects(helper.request("unknown"));
  const inventory = await list(helper);
  const connection = await connect(session, true, inventory);
  await images(session, decode);
  const captureId = randomUUID();
  await assert.rejects(helper.request("start_recording", { captureId, durationMs: 5001 }));
  const finished = next("recording_finished");
  const active = await status("start_recording", { captureId, durationMs: 1000 });
  assert.equal(active.recording.captureId, captureId);
  await readImage(session, "screenshot");
  const { recording } = await finished;
  assert.equal(recording.state, "complete");
  assert.equal(recording.reason, "duration");
  assert.equal(recording.captureId, captureId);
  assert.equal(recording.streamContinues, true);
  assert.equal(recording.videoSamples, 60);
  assert.equal(recording.durationMs, 1000);
  assert.equal(recording.audioSamples, recording.videoSamples);
  assert.equal(recording.droppedAudioSamples + recording.droppedVideoSamples, 0);
  assert.deepEqual((await status("stop_recording")).recording, recording);
  assert.equal((await status("disconnect")).connection, "disconnected");
  // The settings dialog keeps the current list across manual disconnects.
  const reconnected = await connect(session, false, inventory);
  assert.notEqual(reconnected.latestFrame.connectionId, connection.latestFrame.connectionId);
  await assert.rejects(helper.request("start_recording", { captureId, durationMs: 1000 }));
  const firstSample = next("status");
  await status("start_recording", { captureId: randomUUID(), durationMs: 5000 });
  await firstSample;
  const stopped = await status("stop_recording");
  assert.equal(stopped.connection, "connected");
  assert.equal(stopped.recording.reason, "stop");
  assert.equal(stopped.recording.audioSamples, 0);
  assert.deepEqual(events.at(-1).recording, stopped.recording);
  await assert.rejects(helper.request("start_recording", { captureId: randomUUID(), durationMs: 1000 }));
  await helper.close();
  assert.equal(events.at(-1).event, "closed");
  assert.equal(events.filter((event) => event.event === "recording_finished").length, 2);
  for (const clip of [recording, stopped.recording]) {
    const file = await files.verifiedFile(clip);
    await file.handle.close();
    await decode(file.path, clip.videoSamples, clip.audioSamples > 0);
    const report = await inspect(file.path, clip.audioSamples ? "paired" : "video");
    assert.deepEqual([report.width, report.height], [1280, 1152]);
    assert.equal(report.video.samples, clip.videoSamples);
    assert.equal(report.captureLab, undefined);
    if (clip.audioSamples) {
      assert.equal(report.sampleRate, 48000);
      assert.equal(report.channels, 1);
      assert.ok(report.audio.maxGapMs < 1);
      assert.ok(report.audioPeak > 0.1);
      assert.ok(Math.abs(report.audioEndOffsetMs) < 25);
    } else {
      assert.equal(report.audio, undefined);
      await assert.rejects(inspect(file.path, "paired"));
    }
  }

  for (const reason of ["disconnect", "close", "eof"]) {
    const end = await launch(binary, helpers);
    await connect(end, false, await list(end.helper));
    const started = end.next("status");
    await end.status("start_recording", { captureId: randomUUID(), durationMs: 5000 });
    await started;
    if (reason === "disconnect") {
      const result = await end.status("disconnect");
      assert.equal(result.connection, "disconnected");
      assert.deepEqual(end.events.at(-1).recording, result.recording);
    }
    // A pending command makes close() end stdin without sending a close command.
    const pending = reason === "eof" ? end.status("permission_status") : undefined;
    await Promise.all([pending, end.helper.close()]);
    const receipt = end.events.at(-2).recording;
    assert.equal(receipt.reason, reason);
    assert.equal(receipt.state, "complete");
    assert.equal(receipt.devicesReleased, true);
    assert.equal(end.events.at(-1).event, "closed");
    const file = await end.files.verifiedFile(receipt);
    await file.handle.close();
  }
});
