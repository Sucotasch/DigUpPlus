// Parses every window script with Node's own parser; the UI is plain JS with no build step, so this is the check.
import { execFileSync } from "node:child_process";
import { readdirSync } from "node:fs";

const files = readdirSync("shell/ui").filter((name) => name.endsWith(".js")).sort();
for (const name of files) {
  execFileSync(process.execPath, ["--check", `shell/ui/${name}`], { stdio: "inherit" });
}
console.log("UI_JS_OK");
