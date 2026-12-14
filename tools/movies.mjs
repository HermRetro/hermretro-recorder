import { mkdtemp, open, rm, unlink } from "node:fs/promises";
import path from "node:path";

// Keep the backup cleanup local to this invocation, away from retained evidence.
export async function withMovies(root, body) {
  const folder = await mkdtemp(path.resolve(root, "movies-"));
  try {
    return await body({ HERMRETRO_MOVIE_DIR: folder, TMPDIR: folder });
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
}

// Only the two replay processes inherit this anonymous archive.
export async function withArchive(root, body) {
  const name = path.join(root, "replay.tmp");
  const file = await open(name, "wx+", 0o600);
  try {
    await unlink(name);
    return await body(file);
  } finally {
    await file.close();
  }
}
