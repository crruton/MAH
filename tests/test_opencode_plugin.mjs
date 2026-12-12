// Repro for hooks/opencode-guard.js: one file, two OpenCode plugin APIs.
//   V1: default.server() returns "tool.execute.before" (input, output).
//   V2: default.setup(ctx) registers ctx.tool.hook("execute.before", event).
// guard.sh is replaced by a stub, so the test needs no kit, no jq and no OpenCode.
//
//   node tests/test_opencode_plugin.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const kit = mkdtempSync(join(tmpdir(), "mah-opencode-"));
const hooks = join(kit, "hooks");
mkdirSync(hooks);
const stubLog = join(kit, "calls.jsonl");
const stub = join(hooks, "guard.sh");
writeFileSync(
  stub,
  `#!/usr/bin/env bash
input=$(cat)
printf '%s\\n' "$input" >> "$STUB_LOG"
case "$input" in
  *DENY*)  echo "Blocked by guard-test: DENY" >&2; exit 2 ;;
  *ASK*)   echo '{"hookSpecificOutput":{"permissionDecision":"ask","permissionDecisionReason":"human must confirm: ASK"}}'; exit 0 ;;
  *REDACT*)  echo '{"hookSpecificOutput":{"updatedInput":{"command":"masked-command"}}}'; exit 0 ;;
esac
exit 0
`,
  "utf8",
);
chmodSync(stub, 0o755);

const src = readFileSync(join(here, "..", "hooks", "opencode-guard.js"), "utf8");
const pluginPath = join(kit, "harness-guard.mjs");
// run.py replaces every ${KIT}: the header comment names it too, so the const must be replaced as well.
writeFileSync(pluginPath, src.replaceAll("${KIT}", kit.replace(/\\/g, "/")), "utf8");

process.env.STUB_LOG = stubLog;
if (process.platform === "win32" && !process.env.HARNESS_BASH) {
  // On Windows a bare "bash" can start WSL (barrier B22): use Git Bash.
  for (const p of ["C:/Program Files/Git/bin/bash.exe", "C:/Program Files (x86)/Git/bin/bash.exe"]) {
    if (spawnSync(p, ["-c", "true"]).status === 0) {
      process.env.HARNESS_BASH = p;
      break;
    }
  }
}

const mod = await import(pathToFileURL(pluginPath).href);
const calls = () =>
  readFileSync(stubLog, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
const lastCall = () => calls()[calls().length - 1];

let checks = 0;
const ok = (cond, msg) => {
  assert.ok(cond, msg);
  checks++;
};

// V2: setup registers "execute.before"; the bash tool is "shell" in OpenCode 2.
let hook;
const ctx = {
  tool: {
    hook: async (name, cb) => {
      ok(name === "execute.before", `V2 registers execute.before, got ${name}`);
      hook = cb;
    },
  },
};
await mod.default.setup(ctx);
ok(typeof hook === "function", "V2 setup registers a hook");

const run = (tool, command, session) => hook({ tool, input: { command }, sessionID: session });

run("shell", "RECORD", "s-v2");
let call = lastCall();
ok(call.tool_name === "Bash", `shell maps to Bash, got ${call.tool_name}`);
ok(call.tool_input.command === "RECORD", "the command reaches guard.sh");
ok(call.session_id === "s-v2", "the session id reaches guard.sh");

await assert.rejects(() => run("shell", "DENY"), /Blocked by guard-test: DENY/);
checks++;
await assert.rejects(() => run("shell", "ASK"), /human must confirm: ASK/);
checks++;

const masked = { tool: "shell", input: { command: "REDACT" }, sessionID: "s-v2" };
await hook(masked);
ok(masked.input.command === "masked-command", "B39: V2 replaces the command with the masked one");

// V1: server() returns the same barrier for OpenCode 1.x.
const v1 = await mod.default.server();
ok(typeof v1["tool.execute.before"] === "function", "V1 server() returns tool.execute.before");

const out = { args: { command: "RECORD" } };
await v1["tool.execute.before"]({ tool: "bash", sessionID: "s-v1" }, out);
call = lastCall();
ok(call.tool_name === "Bash", `bash maps to Bash, got ${call.tool_name}`);
ok(call.session_id === "s-v1", "V1 passes the session id");

await assert.rejects(() => v1["tool.execute.before"]({ tool: "bash" }, { args: { command: "DENY" } }), /DENY/);
checks++;

const v1mask = { args: { command: "REDACT" } };
await v1["tool.execute.before"]({ tool: "bash" }, v1mask);
ok(v1mask.args.command === "masked-command", "B39: V1 replaces the command with the masked one");

const file = { tool: "patch", input: { filePath: "C:/repo/package-lock.json" } };
await hook(file);
call = lastCall();
ok(call.tool_name === "Edit", `patch maps to Edit, got ${call.tool_name}`);
ok(call.tool_input.file_path === "C:/repo/package-lock.json", "the file path reaches guard.sh");

console.log(`ok test_opencode_plugin: ${checks} checks`);
