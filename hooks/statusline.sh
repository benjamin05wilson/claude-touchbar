#!/bin/sh
# ClaudeTouchBar status line tap. Saves the status line JSON Claude Code sends (context window,
# cost, model, usage limits) for this terminal, then hands the same input to the status line you
# had before installing (saved in ~/.claude/touchbar/statusline-next), so your status line is unchanged.
input=$(cat)
(
  p=$PPID; tty=""; i=0
  while [ $i -lt 12 ] && [ "$p" -gt 1 ] 2>/dev/null; do
    set -- $(ps -o ppid=,tty= -p "$p" 2>/dev/null)
    [ -z "$1" ] && break
    if [ -n "$2" ] && [ "$2" != "??" ]; then tty=$2; break; fi
    p=$1; i=$((i+1))
  done
  if [ -n "$tty" ]; then
    d="$HOME/.claude/touchbar/state"; mkdir -p "$d"
    printf '%s' "$input" > "$d/$tty.statusline.tmp" && mv "$d/$tty.statusline.tmp" "$d/$tty.statusline.json"
  fi
) >/dev/null 2>&1

next="$HOME/.claude/touchbar/statusline-next"
if [ -s "$next" ]; then
  printf '%s' "$input" | sh -c "$(cat "$next")"
else
  # No status line before: show a small one.
  printf '%s' "$input" | jq -r '"\(.model.display_name // "Claude") · \((.context_window.used_percentage // 0) | floor)% context"' 2>/dev/null
fi
