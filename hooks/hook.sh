#!/bin/sh
# ClaudeTouchBar hook: records what the Claude session in this terminal is doing.
# Writes ~/.claude/touchbar/state/<tty>.json. Prints nothing and always exits 0.
dir="$HOME/.claude/touchbar/state"
input=$(cat)

# Walk up the process tree to the first ancestor attached to a terminal (the claude process),
# and keep going to see which app hosts it.
p=$PPID; tty=""; host="other"; i=0
while [ $i -lt 20 ] && [ "$p" -gt 1 ] 2>/dev/null; do
  set -- $(ps -o ppid=,tty= -p "$p" 2>/dev/null)
  [ -z "$1" ] && break
  if [ -z "$tty" ] && [ -n "$2" ] && [ "$2" != "??" ]; then tty=$2; fi
  case "$(ps -o comm= -p "$p" 2>/dev/null)" in
    *Terminal.app*) host="terminal"; break ;;
    *iTerm*) host="iterm"; break ;;
  esac
  p=$1; i=$((i+1))
done
[ -z "$tty" ] && exit 0
[ -n "$CHIRP_SESSION_ID" ] && host="xirp"

# tmux pane, so the Touch Bar can send keys straight to this session (used for Xirp).
tmux_socket=""; tmux_pane=""
if [ -n "$TMUX" ] && [ -n "$TMUX_PANE" ]; then
  tmux_socket=${TMUX%%,*}; tmux_pane=$TMUX_PANE
fi

mkdir -p "$dir"
f="$dir/$tty.json"
event=$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)

if [ "$event" = "SessionEnd" ]; then rm -f "$f" "$dir/$tty.statusline.json"; exit 0; fi

now=$(date +%s)

# Running subagents: {agent_id: {type, at}}. Entries older than 2 hours are dropped in case a stop was missed.
agents=$(jq -c '.agents // {}' "$f" 2>/dev/null)
[ -z "$agents" ] && agents='{}'
[ "$event" = "SessionStart" ] && agents='{}'
case "$event" in
  SubagentStart|SubagentStop)
    agents=$(printf '%s' "$input" | jq -c --argjson a "$agents" --argjson now "$now" --arg ev "$event" '
      (.agent_id // .subagent_id // "agent") as $id
      | (if $ev == "SubagentStart" then $a + {($id): {type: (.agent_type // .subagent_type // "agent"), at: $now}}
         else $a | del(.[$id]) end)
      | with_entries(select(.value.at > ($now - 7200)))' 2>/dev/null)
    [ -z "$agents" ] && exit 0
    # Only the agent list changes; what the main session is doing stays as it was.
    if [ -f "$f" ]; then
      jq -c --argjson a "$agents" '.agents = $a' "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
    else
      jq -nc --argjson a "$agents" --arg tty "$tty" --arg host "$host" --argjson now "$now" \
        '{event: "SessionStart", tty: $tty, host: $host, at: $now, since: $now, promptAt: 0, agents: $a}' > "$f"
    fi
    exit 0
    ;;
esac
since=$(jq -r '.since // empty' "$f" 2>/dev/null)
prompt_at=$(jq -r '.promptAt // empty' "$f" 2>/dev/null)
if [ "$event" = "UserPromptSubmit" ]; then since=$now; prompt_at=$now; fi
[ -z "$since" ] && since=$now
[ -z "$prompt_at" ] && prompt_at=0

printf '%s' "$input" | jq -c --arg tty "$tty" --arg host "$host" --arg xirp "${CHIRP_SESSION_ID:-}" \
  --arg sock "$tmux_socket" --arg pane "$tmux_pane" \
  --argjson now "$now" --argjson since "$since" --argjson promptAt "$prompt_at" --argjson agents "$agents" \
  '{event: .hook_event_name, session: .session_id, cwd: .cwd, tool: (.tool_name // null),
    message: (.message // null), mode: (.permission_mode // null),
    detail: ((.tool_input.command // .tool_input.file_path // .tool_input.notebook_path // .tool_input.pattern
              // .tool_input.url // .tool_input.query // .tool_input.description // null)
             | if . == null then null else (tostring | gsub("\\s+"; " ") | .[0:120]) end),
    tty: $tty, host: $host, xirpSession: (if $xirp == "" then null else $xirp end),
    tmuxSocket: (if $sock == "" then null else $sock end), tmuxPane: (if $pane == "" then null else $pane end),
    questions: (if .tool_name == "AskUserQuestion" then
                  [(.tool_input.questions // [])[] | {q: (.question // ""), h: (.header // ""),
                    multi: (.multiSelect // false), options: [(.options // [])[] | (.label // "")]}]
                else null end),
    at: $now, since: $since, promptAt: $promptAt, agents: $agents}' \
  > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
exit 0
