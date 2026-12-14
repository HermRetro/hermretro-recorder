# Protocol v1

HermRetro owns the wire schemas in `engine/src/device-capture/native-protocol.js`. The engine launches the verified
helper with `--stdio`. Standard input and output carry one UTF-8 JSON object per line, with one outstanding
request, an 8192-byte request limit including newline and a 64 KiB output limit. The initial `ready` event
announces the session UUID, private directory and protocol limits. Replies echo the exact request UUID.
The engine checks session identity and nondecreasing state sequence on replies and events.

- `permission_status` and `request_permission` (media video or audio) return status. `clock` reports uptime.
- `list` issues an inventory valid across manual reconnects for 60 seconds or until replaced.
  `connect` takes its ID, exact video and optional paired audio IDs and a preview rate.
  A capture callback sends each sample independently to the preview and movie workers.
  A connection is ready after its first published video frame and any selected USB audio.
- `live_frame` leases one immutable JPEG until `release_frame` returns its lease ID. `screenshot` encodes
  the same source pixels directly as PNG. The engine checks private file modes, sizes and SHA-256 digests.
- `start_recording` accepts a capture UUID and duration in milliseconds. The fixture restricts clips to
  1–5 seconds within the v1 limits. The synthetic build generates each 60 Hz pair only when
  the recording worker and writer are ready. Input timestamps drive expiry independently of the
  number of samples accepted. Waiting consumes no media timestamps or gap packets. A 30-second
  wall timer bounds the fixture. Input health uses the same generated timestamps, so slow encoding
  cannot stretch an intentional gap. The stalled-input scenario stops after one pair and verifies
  real-time recording expiry followed by watchdog disconnect. Hardware builds always use real time. A `status` event signals the first sample. The MP4 uses 8× integer
  scaling, source-timed H.264 and optional AAC with the input channel count. `stop_recording` or expiry keeps the connection open.
  Each accepted recording produces one `recording_finished` event before any terminating command's reply.
- `disconnect` clears the connection. `close` or input EOF finalizes active work before `closed` and exit.
  Invalid commands return errors. Invalid framing terminates with `fatal`. The test owns the temporary
  tree until helpers exit and the engine has verified the artifacts.

## Development hardware target

HermRetro still ships the original ModRetro helper. This companion is a development candidate.
Its `src/hardware/` entry point embeds the macOS usage descriptions. The harness checks the version before any device discovery. Only an explicit request can prompt for access. Discovery matches the
Chromatic player and the UVC location, vendor and product against IOKit. Unsupported identifier layouts
are omitted. Audio requires either one linked USB input or a unique driver ID
derived from the same registry node's product, serial and USB audio streaming interface. Duplicate
identities and missing links with no matching driver ID leave Video Only available. The connection request must
still match the original USB registry instance. Real device mappings require manual verification.

The viewer defaults to paired USB audio on macOS. Video Only omits microphone authorization and audio
selection. The hardware target prefers 320 × 288 at the same frame rate and also accepts 160 × 144 video and
optional PCM samples from one AVFoundation session. The preview keeps one pending sample. The recording
worker holds up to twelve pending samples. Before the first video timestamp the writer can retain
another twelve audio packets for alignment. The worker reads the current file size every 15 video frames
or 250 ms of incoming samples, whichever comes first. At 126 MiB it stops taking video, allows trailing
audio to reach the last frame and reserves the remaining 2 MiB for buffered output and MP4 tables.
A clean size stop saves the shorter clip with reason `limit` and its actual duration. Interrupted or
discontinuous media remains partial. Final verification rejects files over 128 MiB regardless of the stop reason.
The generated input uses the same queues at 60 fps with a 48 kHz mono tone. The interrupt fixture simulates
unplug during a leased read and the permission fixture exercises EOF with an unanswered request. The synthetic
`--limit` case lowers the early stop threshold, adds noise below the stripe row and sends video before audio.
It exercises a verified download. The separate `--limit-gap` run omits 24 opening audio packets.
Both retain the 128 MiB final check. The duration trials remove 24 audio packets or 12 video frames
at fixed positions and require exact sample counts, partial receipts and zero encoder drops.

A stalled input, interruption or selected device change shuts down both inputs. A readable interrupted MP4
gets a partial receipt for recovery. Shutdown joins outstanding encoder work before reporting release.
No hardware is opened by the automated suite. Live comparison, both Mac architectures and full-duration
capture remain required before changing which helper ships.
