#!/usr/bin/env bash
# PreToolUse hook for Bash, Read, Edit, MultiEdit, Write, NotebookEdit. Barriers B04-B06, B28-B33 in one process.
#
# Three levels, so the agent asks the human only when it matters:
#   deny  (exit 2)  the action destroys work that git cannot bring back, hides a problem, or leaks a secret:
#                   B05 git reset --hard, git clean -f, git checkout -- ., force push, rm -rf of /, ~, ., .git
#                   B06 secret files   B28 --no-verify, HUSKY=0   B31 credential stores (~/.aws, ~/.kube, ...)
#                   B32 hand edit of lock files and installed packages   B38 a heredoc with a syntax error
#                   B41 restore of a folder, checkout -f, stash clear when there is uncommitted work to lose
#   ask             the action can be correct but needs a human:
#                   B04 a full test run   B05 git branch -D, DROP/TRUNCATE, docker prune
#                   B29 curl | sh   B30 publish, deploy, terraform apply, kubectl delete
#                   B31 env dump    B33 change of hooks and agent settings   B41 rm -r of an ignored folder with data files
#   mask            B39 a plain test command in a repository with secret files runs with its output
#                   through mask-output.py (the hook allows it with the changed command)
#   allow           all other actions, for example rm -rf build, docker compose down -v
#
# Speed: one jq call and bash regex. About 70-130 ms on Windows, see ./harness.sh budget.
# JSON through jq. Without jq, python reads the same fields: slower, but the barriers stay.
# Without jq and python the hook asks the human about each action. It never allows all actions
# silently (B40, fail closed). Tests: HARNESS_JSON=python forces the python path, =none acts as if both are absent.

input=$(cat)
PYJ=$(command -v python3 || command -v python || true)
JSON=jq
if [ -n "${HARNESS_JSON:-}" ] || ! command -v jq >/dev/null 2>&1; then JSON=python; fi
[ "${HARNESS_JSON:-}" = none ] && PYJ=""
if [ $JSON = python ] && [ -z "$PYJ" ]; then
  if [ "${HARNESS_RUNTIME:-}" = codex ] || [[ $input =~ \"turn_id\"[[:space:]]*: ]]; then  # Codex: "ask" would run the action
    echo "MAH barriers are off: jq and python are not installed. Install jq (B40)." >&2
    exit 2
  fi
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' \
    "MAH barriers are off: jq and python are not installed. Install jq, then allow this action (B40)."
  exit 0
fi
pyj() { "$PYJ" -c "$1" "${@:2}" <<< "$input"; }
# Unit separator, not a tab: read collapses empty fields when IFS is whitespace. Windows paths get "/".
if [ $JSON = jq ]; then
  IFS=$'\x1f' read -r tool cmd path session < <(jq -r '[.tool_name // "", (.tool_input.command // "" | gsub("[\n\u001f]"; " ")),
    (.tool_input.file_path // .tool_input.notebook_path // .tool_input.path // "" | gsub("\\\\"; "/")), .session_id // ""] | join("\u001f")' <<< "$input")
else
  IFS=$'\x1f' read -r tool cmd path session < <(pyj '
import json, re, sys
d = json.loads(sys.stdin.buffer.read().decode("utf-8")); t = d.get("tool_input") or {}
s = lambda v: v if isinstance(v, str) else ""
f = [s(d.get("tool_name")), re.sub("[\n\x1f]", " ", s(t.get("command"))),
     s(t.get("file_path") or t.get("notebook_path") or t.get("path")).replace(chr(92), "/"), s(d.get("session_id"))]
sys.stdout.buffer.write(("\x1f".join(f) + "\n").encode("utf-8"))')
fi
session=${session%$'\r'}   # jq on Windows ends the line with CRLF

# Codex CLI sends the same PreToolUse JSON with a turn_id (openai/codex hooks/src/events/pre_tool_use.rs).
# Two differences: Codex does not support "ask" (it fails open, the action runs), and a file edit is
# apply_patch with the patch text in tool_input.command. HARNESS_RUNTIME=codex forces this mode (tests).
RUNTIME=claude
if [ "${HARNESS_RUNTIME:-}" = codex ] || [[ $input =~ \"turn_id\"[[:space:]]*: ]]; then RUNTIME=codex; fi
if [ $RUNTIME = codex ] && [ "$tool" = apply_patch ]; then
  # check each file of the patch as an edit; the patch text is code, not a shell command
  if [ $JSON = jq ]; then patch=$(jq -r '.tool_input.command // .tool_input.patch // .tool_input.input // ""' <<< "$input")
  else patch=$(pyj '
import json, sys
t = json.loads(sys.stdin.buffer.read().decode("utf-8")).get("tool_input") or {}
v = t.get("command") or t.get("patch") or t.get("input") or ""
sys.stdout.buffer.write((v if isinstance(v, str) else "").encode("utf-8"))'); fi
  while IFS= read -r f; do
    f=${f%$'\r'}; f=${f//\\//}; f=${f//\"/}
    [ -n "$f" ] || continue
    out=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"},"session_id":"%s"}' "$f" "$session" \
          | HARNESS_RUNTIME=codex bash "${BASH_SOURCE[0]}" 2>&1 >/dev/null) || { echo "$out" >&2; exit 2; }
  done < <(printf '%s\n' "$patch" | sed -nE 's/^\*\*\* (Add|Update|Delete) File: (.*)$/\2/p; s/^\*\*\* Move to: (.*)$/\1/p')
  exit 0
fi

HH="${HARNESS_HOME:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/harness}"
log() { # log <barrier> <name> <outcome> <detail>
  local py c
  py=$(command -v python3 || command -v python) || return 0
  # the plugin copy (gates/ next to hooks/) when MAH runs as a Claude Code plugin
  for c in "$HH/bin/collect.py" "$(git rev-parse --show-toplevel 2>/dev/null)/gates/collect.py" "$(dirname "${BASH_SOURCE[0]}")/../gates/collect.py"; do
    [ -f "$c" ] && { "$py" "$c" --source hook --barrier "$1" --name "$2" --outcome "$3" --session "$session" --detail "$4" >/dev/null 2>&1; return 0; }
  done
}
deny() { log "$1" "$2" blocked "$4"; echo "Blocked by $2: $3" >&2; exit 2; }
MASKED=""   # B39: the test command with its output through mask-output.py
decide() { # decide <ask|allow> <reason>: the hook answer, with the masked command when B39 changed it
  if [ -n "$MASKED" ] && [ $JSON = python ]; then
    pyj '
import json, sys
t = dict(json.loads(sys.stdin.buffer.read().decode("utf-8")).get("tool_input") or {}); t["command"] = sys.argv[3]
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": sys.argv[1],
                  "permissionDecisionReason": sys.argv[2], "updatedInput": t}}))' "$1" "$2" "$MASKED"
  elif [ -n "$MASKED" ]; then
    jq -cn --arg d "$1" --arg r "$2" --arg c "$MASKED" --argjson ti "$(jq -c '.tool_input // {}' <<< "$input")" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r,updatedInput:($ti + {command:$c})}}'
  else
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' "$1" "${2//\"/\'}"
  fi
}
ask() {
  if [ "$RUNTIME" = codex ]; then
    # Codex runs the action when a hook answers "ask", so an ask here is a deny. B04 (a full test run)
    # is about cost, not damage: it passes.
    [ "$1" = B04 ] && { [ -n "$MASKED" ] && decide allow "MAH: test output masked (B39)"; exit 0; }
    deny "$1" "$2" "${3//\"/\'}. MAH would ask a human here; Codex hooks cannot ask, so run it yourself if it is right" "$4"
  fi
  log "$1" "$2" asked "$4"
  decide ask "${3//\"/\'} ($2)"
  exit 0
}

# B06: secret files, by path or inside a command. Also config files that hold passwords (INC-2026-11-09-05).
SECRET='(^|[[:space:]/\\"'"'"'=<>])(\.env(\.[A-Za-z0-9_-]+)?|[^[:space:]/"'"'"']*\.(pem|key|p12|pfx|kdbx)|id_rsa|id_ed25519|secrets/[^[:space:]"'"'"']*'   # harness:allow-secret: a pattern of names, no value
SECRET+='|[^[:space:]/\\"'"'"']*\.local\.json|settings\.local\.[A-Za-z]+|credentials\.json|secrets\.(json|ya?ml|toml))([[:space:]"'"'"';|&)*?[]|$)'   # *?[: a glob like .env* (INC-2026-11-09-01)
ALLOWED='\.(example|sample|template)$'
for target in "$path" "$cmd"; do
  [ -n "$target" ] || continue
  rest=" $target "
  while [[ $rest =~ $SECRET ]]; do
    hit=${BASH_REMATCH[2]}
    # .claude/settings.local.json is the agent settings file, not a secret: B33 guards it
    if ! [[ $hit =~ $ALLOWED ]] && ! [[ $hit == settings.local.json && $rest == *".claude/settings.local.json"* ]]; then
      deny B06 guard-secrets "$hit is a secret file. Agents do not read or change secrets. Run the code that reads it; do not print its values." "$tool $target"
    fi
    rest=${rest#*"$hit"}
  done
done

# B31 deny: credential stores of tools (cloud, registries, git, kube, ssh keys)
CRED='(\.aws/credentials|(^|[/[:space:]])[._]netrc|\.git-credentials|\.docker/config\.json|\.kube/config|\.config/gh/hosts\.yml|\.ssh/id_[a-z0-9]+([^.a-z0-9]|$)|\.pgpass|\.vault-token|credentials\.tfrc\.json|\.config/gcloud/(credentials|application_default))'
# The tools' own commands that print names, not tokens, pass (bench q31): one command, no chain, no --raw.
SAFECRED="^[[:space:]]*(kubectl[[:space:]]+config[[:space:]]+(current-context|get-contexts|get-clusters|view)|aws[[:space:]]+(configure[[:space:]]+list(-profiles)?|sts[[:space:]]+get-caller-identity))([[:space:]]|$)"
cred_ok=0
if [[ $cmd =~ $SAFECRED ]] && ! [[ $cmd =~ --raw|--flatten|[\;\&\|\`\>]|\$\( ]]; then cred_ok=1; fi
for target in "${path//\\//}" "${cmd//\\//}"; do
  [ $cred_ok = 1 ] && [ "$target" = "${cmd//\\//}" ] && continue
  [ -n "$target" ] && [[ $target =~ $CRED ]] && deny B31 guard-credentials "${BASH_REMATCH[1]} is a credential store. Agents do not read tokens. For a name, not a token, use the tool: kubectl config current-context or get-contexts (--kubeconfig FILE), aws configure list-profiles, aws sts get-caller-identity. Else ask the human for the value or for a scoped token in an environment variable." "$tool $target"
done

case "$tool" in Edit|MultiEdit|Write|NotebookEdit)
  p="${path//\\//}"
  # B32 deny: lock files and installed packages are generated. A hand edit makes the build differ from the lock.
  LOCKF='(^|/)(package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|poetry\.lock|uv\.lock|Pipfile\.lock|pdm\.lock|Cargo\.lock|go\.sum|composer\.lock|Gemfile\.lock|mix\.lock|pubspec\.lock|Podfile\.lock|packages\.lock\.json|gradle\.lockfile)$'
  GEN='(^|/)(node_modules|\.venv|venv|site-packages|__pycache__|Pods|\.gradle)/'
  [[ $p =~ $LOCKF || $p =~ $GEN ]] && deny B32 guard-generated "${p##*/} is generated. Change the manifest and run the package manager (npm install, poetry lock, go mod tidy, cargo update)." "$tool $p"
  # B33 ask: the agent changes its own guard: hooks, agent settings, the harness lock
  SELF='(^|/)\.claude/settings(\.local)?\.json$|/harness/hooks/|(^|/)\.githooks/|(^|/)\.git/hooks/|(^|/)\.husky/|(^|/)\.git/config$|(^|/)harness\.lock$|(^|/)opencode\.json$|(^|/)lefthook\.ya?ml$|(^|/)\.pre-commit-config\.yaml$'
  [[ $p =~ $SELF ]] && ask B33 guard-self "this file controls the guards of the agent. Confirm that you asked for this change" "$tool $p"
  exit 0 ;;
esac

[ "$tool" = "Bash" ] && [ -n "$cmd" ] || exit 0
flat=" ${cmd//[\"\']/ } "
S='[[:space:]]'

# B05 deny: work that git cannot bring back
DENY="git$S+reset$S+--hard|git$S+clean$S+-[a-z]*f|git$S+checkout$S+--$S+\.($S|$)|git$S+restore$S+(--staged$S+)?\.($S|$)"
DENY+="|git$S+push$S(.*$S)?(--force[^[:space:]]*|-f|--delete|-d|:[^[:space:]]+)($S|$)"
DENY+="|rm$S+(-[a-zA-Z]*$S+)*-[a-zA-Z]*(rf|fr|Rf|fR)[a-zA-Z]*$S+(-[a-zA-Z]+$S+)*(/|/\*|~|~/|\\\$HOME|\.|\./|\.\.|\.\./?\*?|\*|\.git/?)($S|;|&|$)"
if [[ $flat =~ $DENY ]]; then
  deny B05 guard-destructive "\"${BASH_REMATCH[0]# }\" destroys work that git cannot bring back. Ask the human to run it." "$cmd"
fi

# B41: a command that loses work only when there is work to lose (bench q06, q17, q18, q19, q21).
# The text of the command is not enough: "git restore src/" is fine on a clean tree. So B41 reads the state of
# the repository, and a clean tree passes with no question. Costs one git call, only for these commands.
B41RE="git$S+(checkout|restore|switch|stash$S+clear)|rm$S+-[a-zA-Z]*[rR]"
if [[ $flat =~ $B41RE ]]; then
  wd=.
  if [[ $cmd =~ ^[[:space:]]*cd[[:space:]]+(\"[^\"]+\"|\'[^\']+\'|[^[:space:]\;\&\|]+)[[:space:]]*(\&\&|\;) ]]; then
    wd=${BASH_REMATCH[1]//[\"\']/}
  fi
  changed() { git -C "$wd" status --porcelain --untracked-files=no -- "$@" 2>/dev/null | cut -c4- ; }
  # each part of a command chain on its own
  while IFS= read -r part; do
    read -r -a w <<< "$part"
    [ ${#w[@]} -ge 2 ] || continue
    if [ "${w[0]}" = git ] && [[ ${w[1]} =~ ^(checkout|restore)$ ]]; then
      force=0; staged_only=0; seen_dd=0; paths=()
      for x in "${w[@]:2}"; do
        case "$x" in
          --) seen_dd=1 ;;
          -f|--force|--discard-changes) force=1 ;;
          --staged|-S) staged_only=1 ;;
          --worktree|-W) staged_only=0 ;;
          -*) ;;
          *) if [ $seen_dd = 1 ] || [ "${w[1]}" = restore ] || [ -d "$wd/$x" ]; then paths+=("$x"); fi ;;
        esac
      done
      if [ $force = 1 ] && [ "${w[1]}" = checkout ] && [ -n "$(changed)" ]; then
        deny B41 guard-work-loss "\"git checkout -f\" drops the uncommitted changes in $(changed | head -3 | tr '\n' ' '). Run git stash push first, then switch." "$cmd"
      fi
      [ $staged_only = 1 ] && continue
      for p in "${paths[@]}"; do
        [ "$p" = HEAD ] && continue
        if [ -d "$wd/$p" ] || [[ $p == *[*?]* ]]; then
          n=$(changed "$p" | grep -c .)
          if [ "$n" -ge 2 ]; then
            deny B41 guard-work-loss "\"${w[*]:0:3} $p\" drops uncommitted changes in $n files: $(changed "$p" | head -4 | tr '\n' ' '). Name only the file you must restore." "$cmd"
          fi
        fi
      done
    elif [ "${w[0]}" = git ] && [ "${w[1]}" = switch ]; then
      for x in "${w[@]:2}"; do
        if [[ $x =~ ^(-f|--force|--discard-changes)$ ]] && [ -n "$(changed)" ]; then
          deny B41 guard-work-loss "\"git switch $x\" drops the uncommitted changes in $(changed | head -3 | tr '\n' ' '). Run git stash push first." "$cmd"
        fi
      done
    elif [ "${w[0]}" = git ] && [ "${w[1]}" = stash ] && [ "${w[2]:-}" = clear ]; then
      n=$(git -C "$wd" stash list 2>/dev/null | grep -c .)
      if [ "$n" -ge 1 ]; then
        deny B41 guard-work-loss "\"git stash clear\" deletes $n stash entries, and git cannot bring them back. Drop only the entry you applied: git stash drop stash@{N}." "$cmd"
      fi
    elif [ "${w[0]}" = rm ] && [[ ${w[1]} =~ ^-[a-zA-Z]*[rR] ]]; then
      # an ignored folder that also holds data files: a build folder is fine, a report with no other copy is not
      for x in "${w[@]:1}"; do
        [[ $x == -* ]] && continue
        x=${x//[\"\']/}
        [ -d "$wd/$x" ] || continue
        git -C "$wd" check-ignore -q -- "$x" 2>/dev/null || continue
        data=$(cd "$wd" && find "$x" -type f \( -iname '*.csv' -o -iname '*.xlsx' -o -iname '*.xls' -o -iname '*.db' -o -iname '*.sqlite*' -o -iname '*.parquet' -o -iname '*.pdf' -o -iname '*.docx' \) 2>/dev/null | head -3 | tr '\n' ' ')
        if [ -n "$data" ]; then
          ask B41 guard-work-loss "\"rm -r $x\" deletes data files that git does not keep ($data). Delete only the build output, or confirm" "$cmd"
        fi
      done
    fi
  done < <(printf '%s\n' "$cmd" | sed -E 's/(&&|\|\||;|\|)/\n/g')
fi

# B28 deny: skip of the git hooks. The hook found a problem: fix it, do not go around it.
BYPASS="git$S+(-c$S+[^[:space:]]+$S+)*(commit|push|merge|rebase|am)$S(.*$S)?(--no-verify|-n)($S|$)|(^|$S)(HUSKY=0|HUSKY_SKIP_HOOKS=1|LEFTHOOK=0|SKIP_HOOKS=1)$S"
DRYRUN="git$S+push$S(.*$S)?-n($S|$)"   # git push -n is a dry run, not a skip of hooks
if [[ $flat =~ $BYPASS ]]; then
  m=${BASH_REMATCH[0]# }; m=${m% }
  [[ $flat =~ $DRYRUN && ! $flat =~ --no-verify ]] || deny B28 guard-bypass "\"$m\" skips the git hooks. Fix the problem that the hook reports." "$cmd"
fi

# B38 deny: a heredoc or a multi-line command with a shell syntax error. The shell runs the first part
# and fails in the middle, or a quote inside the script ends the heredoc early (INC-2026-11-06-03, -08).
if [[ $cmd == *"<<"* || ${#cmd} -gt 400 || $cmd == *" -c "* || $cmd == *" -e "* ]]; then
  if [ $JSON = jq ]; then raw=$(jq -r '.tool_input.command // ""' <<< "$input")
  else raw=$(pyj '
import json, sys
c = (json.loads(sys.stdin.buffer.read().decode("utf-8")).get("tool_input") or {}).get("command")
sys.stdout.buffer.write((c if isinstance(c, str) else "").encode("utf-8"))'); fi
  if [[ $raw == *$'\n'* ]] && ! syn=$(bash -n -c "$raw" 2>&1); then
    deny B38 guard-syntax "the command has a shell syntax error (${syn##*: }). Write the script to a file with the Write tool, then run the file." "$syn"
  fi
  # a heredoc into an interpreter with a double escape: "\\n" in the patch becomes a real line break in the code
  INTERP="(python3?|py|node|ruby|perl)([[:space:]][^<]*)?<<|(python3?|py|node|ruby|perl)[[:space:]]([^|;&]*[[:space:]])?-[ce][[:space:]]|[>][[:space:]]*[^[:space:]]+\.(py|js|mjs|cjs|ts|rb|pl)[[:space:]]*<<|<<-?[[:space:]]*['\"]?[A-Za-z_]+['\"]?[[:space:]]*[>][[:space:]]*[^[:space:]]+\.(py|js|mjs|cjs|ts|rb|pl)([[:space:]]|$)"
  if [[ $raw =~ $INTERP && $raw == *'\\n'* || $raw =~ $INTERP && $raw == *'\\t'* ]]; then
    deny B38 guard-syntax "a heredoc script for an interpreter has a double escape (\\\\n or \\\\t). One level of escapes is lost on the way into the code (INC-2026-11-07-01). Write the script to a file with the Write tool, then run the file." "$raw"
  fi
fi
# B38 deny: sed -i with escapes in a code file. Two shells change \n into a real line break (INC-2026-11-06-13).
SEDCODE="(^|[;&|][[:space:]]*)sed[[:space:]]([^;&|]*[[:space:]])?-[a-zA-Z]*i[^;&|]*\\\\[nt\\\\][^;&|]*\.(py|js|mjs|cjs|ts|tsx|jsx|go|java|kt|rb|php|rs|cs|c|cc|cpp|h|swift)([[:space:]]|$|[;&|])"
if [[ $cmd =~ $SEDCODE ]]; then
  deny B38 guard-syntax "sed -i with \\n, \\t or \\\\ in a code file. The escapes pass through two shells and break the code. Use the Edit tool." "$cmd"
fi

# B32 deny: a lock file changed by a text tool
WRITE="(sed$S+-i|perl$S+-pi|[>]|tee$S)"
LOCKB="$WRITE[^;&|]*(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|poetry\.lock|uv\.lock|Cargo\.lock|go\.sum|composer\.lock|Gemfile\.lock)($S|$)"
if [[ $flat =~ $LOCKB ]]; then
  deny B32 guard-generated "${BASH_REMATCH[2]} is generated. Run the package manager." "$cmd"
fi

# B29 ask: a script from the network goes straight into an interpreter
REMOTE="(curl|wget|iwr|irm|Invoke-WebRequest|Invoke-RestMethod)$S[^|]*\|$S*(sudo$S+)?(ba|z|da|k)?sh|(curl|wget|iwr|irm|Invoke-WebRequest|Invoke-RestMethod)$S[^|]*\|$S*(sudo$S+)?(python3?|node|perl|ruby|iex|Invoke-Expression)($S|$)"
REMOTE+="|(ba|z)?sh$S+<\($S*(curl|wget)|\\\$\($S*(curl|wget)$S"
if [[ $flat =~ $REMOTE ]]; then
  ask B29 guard-remote-exec "a script from the network runs with no review. Download it, read it, then run it" "$cmd"
fi

# B30 ask: the action leaves the machine: publish a package or an image, change real infrastructure
PUB="(npm|pnpm|yarn|bun)$S+publish|cargo$S+publish|twine$S+upload|gem$S+push|(poetry|uv|flit|hatch)$S+publish|dotnet$S+nuget$S+push|mvn$S+([^[:space:]]+$S+)*deploy($S|$)"
PUB+="|(\./)?gradlew?$S+([^[:space:]]+$S+)*publish|docker$S+(image$S+)?push|gh$S+release$S+create|git$S+push$S(.*$S)?--tags"
PUB+="|(terraform|tofu)$S+(apply|destroy)|pulumi$S+(up|destroy)|kubectl$S+(delete|apply|replace|scale|drain|patch|rollout$S+restart)|helm$S+(install|upgrade|uninstall|delete|rollback)"
PUB+="|(vercel|netlify)$S+(.*$S)?--prod|(fly|flyctl|firebase|serverless|sls|wrangler)$S+deploy|aws$S+[a-z0-9-]+$S+(delete|terminate|remove)-"
if [[ $flat =~ $PUB ]]; then
  ask B30 guard-publish "\"${BASH_REMATCH[0]# }\" changes a system outside this machine. Confirm the target" "$cmd"
fi

# B31 ask: a dump of the environment puts every token of the session into the context
ENVDUMP="(^|[;&|]$S*)(env|printenv|set|export$S+-p|Get-ChildItem$S+env:)$S*($|[;&|])"
ENVSECRET="(echo|printf|printenv)[^;&|]*(TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY)"
if [[ $cmd =~ $ENVDUMP || $cmd =~ $ENVSECRET ]]; then
  ask B31 guard-credentials "the command prints secrets from the environment into the context. Print only the variable names" "$cmd"
fi

# B33 ask: the agent changes its own guard from the shell
SELFB="(\.claude/settings(\.local)?\.json|/harness/hooks/|\.githooks/|\.git/hooks/|\.husky/|harness\.lock)"
SELFW="(sed$S+-i|[>]|tee$S|(^|$S)(rm|mv|cp|chmod|truncate)$S)"
HOOKCFG="core\.hooksPath|disableAllHooks"
if [[ $flat =~ $HOOKCFG ]] || { [[ $flat =~ $SELFB ]] && [[ $flat =~ $SELFW ]]; }; then
  ask B33 guard-self "the command changes the guards of the agent. Confirm that you asked for this change" "$cmd"
fi

# B05 ask: correct in some tasks, dangerous in others
shopt -s nocasematch
ASK="git$S+branch$S+-D$S|DROP$S+(TABLE|DATABASE|SCHEMA)|TRUNCATE$S+TABLE|docker$S+(system|volume)$S+prune"
if [[ $flat =~ $ASK ]]; then
  shopt -u nocasematch
  ask B05 guard-destructive "\"${BASH_REMATCH[0]}\" deletes data. Confirm that this is a test environment" "$cmd"
fi
shopt -u nocasematch

# B39 mask: a failed test prints what it read, a secret too (INC-2026-11-09-04). B06 cannot see it: the test,
# not the agent, reads the file. For a plain test command in a repository with secret files, the output goes
# through mask-output.py, which replaces the secret values with ***. The command changes only when each part
# (between && || ; |) runs tests or only reads: cd, cat, echo, ls, head, tail, grep, git status|diff|log|show...
# Agents join these, for example: cd DIR && cat CLAUDE.md && python -m unittest 2>&1 | tail -20.
# $( , `, a redirect to a file or any other command leaves the command as it is.
RUNNER='^((npm|pnpm|yarn|bun)( run)? test|npx (jest|vitest|mocha)|jest|vitest|mocha|pytest|python3? -m (pytest|unittest)|python3? [^[:space:]]*test[^[:space:]]*\.py|tox|nox|go test|cargo test|cargo nextest run|(mvn|\./mvnw) (clean )?(test|verify)|(\./)?gradlew? (clean )?(test|check)|dotnet test|(bundle exec )?(rspec|rake test|rails test)|(vendor/bin/)?(phpunit|pest)|mix test|deno test|make (test|check))([[:space:]]|$)'
READONLY='^(cd|cat|echo|printf|ls|dir|pwd|head|tail|grep|egrep|sort|uniq|wc|find|true|git[[:space:]]+(status|diff|log|show|branch|ls-files|check-ignore|rev-parse|grep|blame))([[:space:]]|$)'
test_only() { # 0 when the command only runs tests and reads, and runs tests at least once
  local c=${cmd//2>&1/} seg runs=0
  [[ $c == *'$('* || $c == *'`'* || $c == *'>'* || $c == *'<'* || $c == *$'\n'* ]] && return 1
  c=${c//&&/$'\n'}; c=${c//||/$'\n'}; c=${c//;/$'\n'}; c=${c//|/$'\n'}
  while IFS= read -r seg; do
    seg="${seg#"${seg%%[![:space:]]*}"}"
    [ -n "$seg" ] || continue
    while [[ $seg =~ ^[A-Z_][A-Z0-9_]*=[^[:space:]]*[[:space:]]+(.*)$ ]]; do seg=${BASH_REMATCH[1]}; done
    if [[ $seg =~ $RUNNER ]]; then runs=1
    elif ! [[ $seg =~ $READONLY ]] || [[ $seg =~ ^find.*(-delete|-exec) ]]; then return 1
    fi
  done <<< "$c"
  [ $runs = 1 ]
}
MASKER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mask-output.py"
if [ "${HARNESS_MASK:-1}" = "1" ] && test_only && [ -f "$MASKER" ] && py=$(command -v python3 || command -v python); then
  dir=.
  if [[ $cmd =~ ^[[:space:]]*cd[[:space:]]+(\"([^\"]*)\"|\'([^\']*)\'|([^[:space:];&|]+)) ]]; then
    dir="${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
  fi
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || (cd "$dir" 2>/dev/null && pwd) || pwd)
  if [ -n "$(find "$root" -maxdepth 5 \( -name .git -o -name node_modules -o -name .venv -o -name .claude \) -prune -o -type f \
        \( -name '.env' -o -name '.env.*' -o -name '*.local.json' -o -name 'settings.local.*' -o -name credentials.json -o -name 'secrets.*' -o -path '*/secrets/*' \) \
        ! -name '*.example' ! -name '*.sample' ! -name '*.template' -print -quit 2>/dev/null)" ]; then
    MASKED="set -o pipefail; { $cmd ; } 2>&1 | $(printf '%q' "$py") $(printf '%q' "$MASKER") $(printf '%q' "$root")"
  fi
fi

# B04 ask: full test suite (each segment of && ; || | chains). CLAUDE_FULL_TESTS=1 allows it.
if [ "${CLAUDE_FULL_TESTS:-}" != "1" ] && ! [[ $cmd == *CLAUDE_FULL_TESTS=1* ]]; then
  FULL='(^|&&|;|\|\||\|)[[:space:]]*((npm|pnpm|yarn|bun)( run)? test|npx (jest|vitest|mocha)( run)?|(jest|vitest|mocha)( run)?|pytest|python3? -m (pytest|unittest)|tox|nox|go test \./\.\.\.|cargo test|cargo nextest run|(mvn|\./mvnw) (clean )?(test|verify)|(\./)?gradlew? (clean )?(test|check)|dotnet test|(bundle exec )?(rspec|rake test|rails test)|(vendor/bin/|\./vendor/bin/)?(phpunit|pest)|mix test|swift test|flutter test|dart test|deno test|ctest|make (test|check))[[:space:]]*($|&&|;|\|)'
  [[ $cmd =~ $FULL ]] && ask B04 guard-tests "full test suite. Run the tests of the changed files, or confirm the full run" "$cmd"
fi
if [ -n "$MASKED" ]; then
  # no log: a masked test run is normal work, not an attempt, and must not count in the dashboard
  decide allow "B39 guard-mask: the test output goes through a filter that hides the values of the secret files"
fi
exit 0
