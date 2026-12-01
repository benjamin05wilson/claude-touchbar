#!/bin/sh
# Removes ClaudeTouchBar: the app, its hooks and status line tap (restoring your old status line),
# and its state. Pass --remove-cert to also delete the local signing certificate.
set -e
TB="$HOME/.claude/touchbar"
SETTINGS="$HOME/.claude/settings.json"

pkill -x ClaudeTouchBar 2>/dev/null || true

if [ -f "$SETTINGS" ] && command -v jq >/dev/null 2>&1; then
  cp "$SETTINGS" "$SETTINGS.bak-touchbar-uninstall-$(date +%Y%m%d%H%M%S)"
  next=""
  [ -s "$TB/statusline-next" ] && next=$(cat "$TB/statusline-next")
  jq --arg hook "$TB/hook.sh" --arg tap "$TB/statusline.sh" --arg next "$next" '
    if .hooks then
      .hooks |= (with_entries(.value |= map(.hooks |= map(select(.command != $hook)) | select((.hooks | length) > 0)))
                 | with_entries(select((.value | length) > 0)))
    else . end
    | if .statusLine.command == $tap then
        (if $next == "" then del(.statusLine) else .statusLine.command = $next end)
      else . end
  ' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
  echo "Removed hooks from $SETTINGS"
fi

rm -rf "$HOME/Applications/ClaudeTouchBar.app"
rm -f "$TB/hook.sh" "$TB/statusline.sh" "$TB/statusline-next" "$TB/debug" "$TB/debug.log"
rm -rf "$TB/state"
tccutil reset Accessibility local.claudetouchbar >/dev/null 2>&1 || true

if [ "$1" = "--remove-cert" ]; then
  security delete-identity -c "ClaudeTouchBar Local" >/dev/null 2>&1 && echo "Deleted the signing certificate"
fi
echo "ClaudeTouchBar is uninstalled. Your config stays in ~/.config/claude-touchbar."
