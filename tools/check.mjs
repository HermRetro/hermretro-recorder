// Keep the real-time recorder alone on the runner. None of these tests opens USB.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const cwd = fileURLToPath(new URL("../", import.meta.url));
function suite(file, seconds, args = []) {
  execFileSync(process.execPath, [
    ...args, "--test", "--test-reporter=spec", "--test-timeout=" + seconds * 1000, "tests/" + file + ".test.mjs",
  ], { cwd, stdio: "inherit" });
}

if (process.platform === "darwin") {
  suite("hermretro", process.env.HERMRETRO_CAPTURE_REPRO === "1" ? 900 : 300,
    ["--import", "./.hermretro/tests/engine/register.mjs"]);
}
suite("benchmark", 120);
suite("replay", 120);
