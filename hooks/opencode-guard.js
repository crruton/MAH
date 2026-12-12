// OpenCode plugin: the same barriers as the Claude Code hook. Each tool call goes to guard.sh.
// guard.sh deny (exit 2) or ask -> the plugin throws, and OpenCode does not run the tool.
// In a headless run there is no human to answer, so "ask" stops the action too.
// Install: copy to <project>/.opencode/plugins/ with ${KIT} replaced by the kit path (bench/run.py does it).
// HARNESS_BASH: the bash to use. On Windows a bare "bash" starts WSL, so give Git Bash (barrier B22).
//
// One file, two plugin APIs (docs: https://opencode.ai/docs/build/plugins/migrate-v1):
//   V1 (OpenCode 1.x): the default export's server() returns the "tool.execute.before" hook (input, output).
//   V2 (OpenCode 2.x): the default export's setup(ctx) registers ctx.tool.hook("execute.before", event).
// V1 calls server() and ignores setup(); V2 calls setup() and ignores server().
import { spawnSync } from "node:child_process";

const KIT = "${KIT}";
// Tool id -> the tool name that guard.sh knows. OpenCode 2 names the bash tool "shell".
const NAMES = {
  bash: "Bash",
  shell: "Bash",
  read: "Read",
  edit: "Edit",
  multiedit: "MultiEdit",
  write: "Write",
  patch: "Edit",
  apply_patch: "Edit",
};

// The PreToolUse payload of Claude Code, built from the arguments of either plugin API.
// Not exported: OpenCode 1.x discovers the plugin among the module's functions.
function payload(tool, args, session) {
  const a = args || {};
  return {
    tool_name: NAMES[tool] || tool,
    tool_input: {
      command: a.command || "",
      file_path: a.filePath || a.file_path || a.path || "",
    },
    session_id: session || "",
  };
}

// Run guard.sh. Throw on deny and ask; return the changed command of B39 (secret mask) or undefined.
function runGuard(p) {
  const r = spawnSync(process.env.HARNESS_BASH || "bash", [`${KIT}/hooks/guard.sh`], {
    input: JSON.stringify(p),
    encoding: "utf8",
  });
  if (r.status === 2) throw new Error((r.stderr || "Blocked by guard.sh").trim());
  if ((r.stdout || "").includes('"permissionDecision":"ask"')) {
    const m = /permissionDecisionReason":"([^"]*)/.exec(r.stdout);
    throw new Error(`Blocked by guard.sh: a human must confirm: ${m ? m[1] : "this action"}`);
  }
  // B39: the guard changed the command (the test output goes through the secret mask)
  try {
    const u = JSON.parse(r.stdout || "{}").hookSpecificOutput?.updatedInput;
    return u && typeof u.command === "string" ? u.command : undefined;
  } catch {
    return undefined; // not JSON: nothing to change
  }
}

// V1: server() returns the hook object.
export const HarnessGuard = async () => ({
  "tool.execute.before": async (input, output) => {
    const command = runGuard(payload(input && input.tool, output && output.args, input && input.sessionID));
    if (command && output && output.args) output.args.command = command;
  },
});

// V2: setup(ctx) registers the hook on the tool domain.
async function before(event) {
  const e = event || {};
  const command = runGuard(payload(e.tool, e.input, e.sessionID));
  if (command && e.input && typeof e.input.command === "string") e.input.command = command;
}

export default {
  id: "mah.guard",
  async setup(ctx) {
    await ctx.tool.hook("execute.before", before);
  },
  server: HarnessGuard,
};
