// Assembles dist/<browser>/ from the compiled scripts, per-browser manifests and icons.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";

const root = new URL(".", import.meta.url).pathname;
const version = JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version;
const scripts = {
  chromium: ["background.js", "content.js", "main-world.js"],
  firefox: ["background.js", "content.js"],
  safari: ["background.js", "content.js"],
};

for (const [target, files] of Object.entries(scripts)) {
  const out = join(root, "dist", target);
  rmSync(out, { recursive: true, force: true });
  mkdirSync(join(out, "js"), { recursive: true });
  for (const file of files) cpSync(join(root, "build/js", file), join(out, "js", file));
  const manifest = readFileSync(join(root, "manifests", `${target}.json`), "utf8").replaceAll("__VERSION__", version);
  JSON.parse(manifest); // validate
  writeFileSync(join(out, "manifest.json"), manifest);
  if (existsSync(join(root, "icons"))) cpSync(join(root, "icons"), join(out, "icons"), { recursive: true });
  console.log(`built dist/${target}`);
}
