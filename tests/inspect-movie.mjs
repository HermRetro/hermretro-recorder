import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { readFile, readdir } from "node:fs/promises";
import path from "node:path";
import { createInterface } from "node:readline";

// Pause between analysis and unlink so even a one-frame movie is observable.
// Use a different TMPDIR to catch accidental use of either temp directory API.
export async function inspectMovie(executable, args, env, file, inspect) {
  const folder = env.HERMRETRO_MOVIE_DIR;
  const child = spawn(executable, args, {
    env: { ...env, TMPDIR: path.dirname(folder), HERMRETRO_TEST_MOVIE_READY: "1" },
    stdio: ["pipe", "ignore", "pipe", file?.fd ?? "ignore"], timeout: file ? 30000 : 20000,
  });
  const done = once(child, "close");
  const errors = [];
  let seen = false;
  try {
    for await (const line of createInterface({ input: child.stderr })) {
      if (line !== "movie ready") {
        errors.push(line);
        continue;
      }
      const movies = (await readdir(folder)).filter((name) => name.endsWith(".mp4"));
      assert.equal(movies.length, 1);
      const movie = path.join(folder, movies[0]);
      assert.equal((await readFile(movie)).toString("ascii", 4, 8), "ftyp");
      seen = true;
      await inspect?.(child, movie);
      if (!child.killed) child.stdin.write("\n");
    }
  } finally {
    child.stdin.end();
    await done;
  }
  assert.ok(seen, errors.join("\n") || "No finished movie observed");
  return { exit: await done, errors: errors.join("\n") };
}
