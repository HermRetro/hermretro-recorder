# Hardware-free qualification

## Generated recording benchmark

From the repository root on macOS with Xcode and Node 22 or newer, run one of the following.

```sh
node tools/benchmark.mjs smoke
node tools/benchmark.mjs suite
node tools/benchmark.mjs endurance
```

The benchmark links no device adapter. It builds in a private temporary directory and removes each
movie after analysis. Redirect stdout to a file under `notes/` to keep the JSON lines. Each line
contains the configuration, changes relative to Core Image and all individual measurements. A negative
size change means a smaller MP4. A negative error change means a closer match to the original palette.

- Smoke runs a one-second menu and scroll. Suite runs two seconds each of title, scrolling tiles,
  sprites, menu, palette cycling, transitions, particles and noise. Each case runs twice in reverse
  order on the second pass, in separate processes, at 160 × 144 and 320 × 288 BGRA, and 320 × 288
  packed 4:2:2. Endurance runs three ten-minute mixed clips at the full-duration bitrate budget.
  Allow time for offline decode in addition to the recording time.
- `coreImage` is the development helper's existing transform. `integer` uses HermRetro's exact
  8× pixel and row replication after native-size conversion when needed. `vImage` uses Accelerate
  for video-range BT.601 or BT.709 with BT.709 primaries. It handles sRGB, SMPTE 240M and BT.709
  transfer curves. Packed trials use a common tagged Rec.709 output, verified on readback. The fixture
  contains pairs of equal pixels sharing chroma. Without a chroma label, unequal luma falls back
  to Core Image. A fallback cannot count as a successful Accelerate trial. Hardware capture still
  defaults to the original Core Image path.
- All trials use the same recording queue, H.264 settings, AAC tone, 60 Hz timestamps and concurrent
  JPEG preview. The benchmark rejects different input hashes, drops, incomplete receipts, missing
  frames, discontinuous audio and decode failures. A busy Mac can fail the real-time trial. CI runs
  deterministic surface and comparison checks without imposing a throughput requirement.
- Raw errors cover two preflight frames. Decoded errors cover every RGB channel of every frame
  against the original uncompressed colors, including any conversion error. Edge error covers blocks
  that differ from their left or upper neighbor. PSNR is omitted at zero error. Per-frame byte counts
  and zero-based keyframe indices come from compressed samples. Preview timing samples the latest
  publication at each source tick. CPU and wall time cover recording and finalization. Peak memory is
  the process high-water mark before decode. The OS GPU counter delta is optional and has no assumed units.

These runs compare development renderers under generated load. Keep the existing renderer and shipped
helper in place pending physical qualification.

## Matched H.264 and HEVC benchmark

Run the generated comparison on a Mac with Xcode and the test dependencies. No device is used.

```sh
node tools/benchmark.mjs encoders
```

The 22-second input extends the seven generated scenes below with four seconds each of moving
objects and scrolling high-contrast tiles. These are synthetic workloads. To use actual device
frames, follow the manual replay setup in HermRetro’s engine/native/capture/README.md and replace the final `replay` argument with
`encoders`. The same paired-only duration limit, temporary raw archive and per-action approvals
apply. A single capture supplies all six trials after release. The driver writes `Encoders.json`
to the private comparison directory. Generated runs print JSON to stdout.

Each trial uses Accelerate at 8×, Rec. 709 and a maximum keyframe gap of 60. H.264 and HEVC
each run at 1,482,612 (the ten-minute paired video budget), 3,000,000 and 8,000,000 bits/s.
The whole comparison fails on an unsupported encode, wrong codec, reordered or missing pictures,
unexpected timing, a renderer fallback or mismatched sampled writer pixels. No encoder is installed.

Compare `targetBitrate` with `videoBitrate`, the compressed packet bits divided by the measured
track duration in seconds. `fileBytes` includes the video-only MP4 container. Read size alongside
`decoded.rgbRMSE`, `edgeRMSE`, `worstFrameRMSE`, per-scene errors and seek delays. Lower errors
mean a closer match. `inputSHA256` covers the entire archive and `sampleSHA256` covers rendered
sample frames, including boundary checks in frame order. All six trials share a process, so peak
memory is cumulative. Offline comparisons cannot qualify live cadence, audio or ten-minute endurance.

## Offline encoder trials

On macOS with the test dependencies installed, run one generated profile at a time.

```sh
node tools/benchmark.mjs profile 60 8000000 auto
```

Choose a maximum keyframe interval of 30, 60 or 120 frames, a video target of 1,000,000 to
8,000,000 bits per second and `auto` or `hardware`. The latter requires a hardware encoder.
Automatic selection does not identify the encoder used.
Optionally append `high`, `nv12` or `high-nv12` to request H.264 High profile, explicit video-range
4:2:0 conversion or both. Omit the variant for the normal BGRA writer path. The NV12 trial checks
both planes against an independent Rec. 709 calculation. `nv12CheckedFrames` counts successful checks. The digest covers
the scaled RGB stage, so `decodeDelta` includes any subsequent NV12 conversion. Encoding resource
measurements include these checks. Use paced trials for performance conclusions.

The report reads `profileIdc` from the encoded H.264 sequence parameter set. High must be 100.
`maxKeyframeGap` includes the tail through the end of the video. `boundaryDecoded` measures frames
around 60, 180, 300 and subsequent midpoints separately from the rotating sample, using the same
positions for every trial. A short clip may have no boundary samples.
 Only the offline test executable
accepts these settings. The benchmark generates a 14-second loop of seven scenes (840 frames
at 320 × 288, 60 Hz, packed 4:2:2) in an anonymous file and replays it through both renderers.
No device, audio or live preview participates. The private temporary directory is removed on exit.

Compare matching input digests and sample indices. Check actual sync indices as the encoder can
insert extra keyframes. `encodeResources` includes rendering, hashing and writer finalization,
excludes later analysis and reports process lifetime peak memory. `seek` measures opening a fresh
reader on a warm file through the first decoded picture at each of 11 validated movie timestamps.
Repeat trials before interpreting small differences. A lower target does not guarantee a smaller
file. Use the paced benchmark for drops, audio and long recordings.

## Capture Lab

Run `node --import ./.hermretro/tests/engine/register.mjs capture-lab/build.mjs TOOLCHAIN_ROOT`
with a prepared toolchain containing GBDK and PyBoy. It builds a source-only CGB project in a new
folder under `notes/` and verifies the result in the emulator. No device is accessed. The cartridge has
no save RAM. Keep the ROM and build products local.

The eight scenes in `capture-lab/reference.json` each last 256 refreshes. The 8 × 8
upper-left marker identifies the scene. Left and Right move between scenes, Start restarts the
sequence and Select toggles a separate timing-v2 screen. Sync flashes at the center for five
ticks every 64 ticks with alternating left and right tones. The verifier checks the color patches,
scene lengths, movement, audio, controls and 2,050 counter frames through the viewer's decoder.
