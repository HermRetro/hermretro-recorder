"""Check the compiled cartridge in the toolchain emulator. No device access."""

import hashlib
import json
import sys

from pyboy import PyBoy


def scene(image):
    def bits(y):
        return sum(int(image[y, x, 0] < 128) << (7 - x) for x in range(8))

    if bits(0) != 0x96 or bits(7) != 0x69:
        return None
    code = bits(3)
    index = (code >> 4) & 7
    assert code == 128 | index << 4 | (7 - index) << 1
    return index


def check(game, chart):
    game.set_emulation_speed(0)
    for _ in range(180):
        game.tick()
        if scene(game.screen.ndarray) == 0:
            break
    hashes = []
    channels = []
    for tick in range(2049):
        image = game.screen.ndarray
        assert scene(image) == tick // 256 % 8, tick
        if tick == 0:
            for i, rgb in enumerate(chart):
                x, y = 20 + i % 4 * 40, 16 + i // 4 * 16
                assert list(image[y, x, :3] >> 3) == rgb, (i, image[y, x])
        hashes.append(hashlib.sha256(image).digest())
        if tick // 256 == 7 and tick % 64 == 32:
            assert image[72, 80, 0] < 10 and not game.sound.ndarray.any()
        if tick // 256 == 7 and tick % 64 == 2:
            assert image[72, 80, 0] > 200
            samples = game.sound.ndarray
            peaks = abs(samples.astype("int16")).max(axis=0)
            assert peaks.max() > 0 and peaks.min() == 0, peaks
            channels.append(int(peaks.argmax()))
        game.tick()
    assert channels == [0, 1, 0, 1], channels
    assert hashes[0] == hashes[-1]
    for index in range(2, 8):
        assert len(set(hashes[index * 256 : (index + 1) * 256])) > 1
    for key, expected in [("right", 1), ("left", 0), ("left", 7), ("start", 0)]:
        game.button(key)
        game.tick(24)
        assert scene(game.screen.ndarray) == expected, key
    game.button("select")
    game.tick(25)
    # Preserve the two rows of tiles consumed by the viewer, including a loop boundary.
    for _ in range(2050):
        frame = game.screen.ndarray
        sys.stdout.buffer.write(frame[32:40, 64:96, 0].tobytes())
        sys.stdout.buffer.write(frame[64:72, 16:144, 0].tobytes())
        game.tick()

    game.button("start")
    game.tick(24)
    assert scene(game.screen.ndarray) == 0


if __name__ == "__main__":
    game = PyBoy(sys.argv[1], window="null", sound_emulated=True)
    try:
        check(game, json.loads(sys.argv[2]))
    finally:
        game.stop(False)
