# HermRetro Recorder

macOS capture companion for [HermRetro](https://github.com/ThePickle31/hermretro).
HermRetro owns the controls, approvals, preview and saved recordings. This process
handles Chromatic USB video, optional paired audio, PNG screenshots and H.264/AAC
recording. It exits with the session. HermRetro still ships its existing helper.

## Development

Use Node 22 or later and Xcode on macOS. The deployment target is macOS 13 on
Apple Silicon and Intel. The packaged executable uses system frameworks only.

```sh
node tools/package.mjs
```

This builds the default Core Image adapter twice, compares universal executable
hashes, checks the extracted zip and writes a new directory under `build/`.
Use a fresh output location for each attempt. The only supported arguments are
`--version` and [`--stdio`](docs/protocol.md). Use HermRetro for all device actions.

## Test against HermRetro

The Mac tests need the actual client and its locked JavaScript dependencies.
From the recorder root, prepare the consumer once and run the suite.

```sh
git clone --no-checkout https://github.com/ThePickle31/hermretro.git .hermretro
git -C .hermretro checkout --detach "$(cat HERMRETRO_REVISION)"
npm ci --prefix .hermretro/tools/npm --ignore-scripts
node tools/check.mjs
```

Linux runs the portable checks without the consumer checkout. Mac tests use
synthetic input. Set `HERMRETRO_CAPTURE_REPRO=1` for repeat universal builds.
See [benchmarks and Capture Lab](docs/testing.md) for offline qualification.
Update the pinned consumer when its capture contract changes and before a release.
Verify both architectures against the intended consumer revision before promotion.

## Distribution

Develop on `dev`. Weekly and manual qualification run CI, package the verified
universal binary and exercise generated video sequentially. Shortened recordings,
drops and decode failures fail qualification. A manual release run on `dev`
repeats qualification on the selected commit, attests the zip and stages a draft
prerelease. Verify provenance against that commit before distribution.

```sh
gh attestation verify ARCHIVE --repo ThePickle31/hermretro-recorder --source-digest COMMIT
```

The development builds have no Developer ID signing or notarization. Hardware
parity and ten-minute endurance remain open. A draft does not change HermRetro.

Extracted from [HermRetro b7ec25f](https://github.com/ThePickle31/hermretro/tree/b7ec25f27f87392f736b87f68cb4cb1f97314ab9).
See [LICENSE](LICENSE) and [upstream engine attribution](ENGINE-LICENSE).
