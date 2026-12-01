#!/bin/sh
# ClaudeTouchBar installer.
#   curl -fsSL https://raw.githubusercontent.com/benjamin05wilson/claude-touchbar/main/install.sh | sh
# or, from a clone:  ./install.sh
#
# Builds the app, makes a local code-signing certificate (so macOS keeps its Accessibility
# permission across updates), installs the Claude Code hooks and status line tap, and starts it.
# Safe to run again to update. Backs up ~/.claude/settings.json first. Undo with ./uninstall.sh.
set -e

REPO="${CLAUDE_TOUCHBAR_REPO:-https://github.com/benjamin05wilson/claude-touchbar.git}"
TB="$HOME/.claude/touchbar"
SETTINGS="$HOME/.claude/settings.json"
CERT="ClaudeTouchBar Local"

say()  { printf '\033[38;5;173m▐▛███▜▌\033[0m %s\n' "$*"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "ClaudeTouchBar is for macOS."
command -v swiftc >/dev/null 2>&1 || fail "Swift isn't installed. Run: xcode-select --install"
command -v jq >/dev/null 2>&1 || fail "jq isn't installed (macOS 15+ includes it). Run: brew install jq"
if ! ioreg -l 2>/dev/null | grep -q -E 'TouchBarUserDevice|AppleEmbeddedOSSupportHost'; then
  say "This Mac doesn't seem to have a Touch Bar. Installing anyway."
fi

# 1. Source: this folder if it's a checkout, otherwise clone or update one.
SRC="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
if [ ! -f "$SRC/Sources/main.swift" ]; then
  SRC="$TB/src"
  if [ -d "$SRC/.git" ]; then
    say "Updating source in $SRC"
    git -C "$SRC" pull --ff-only --quiet
  else
    say "Downloading source to $SRC"
    mkdir -p "$TB"
    git clone --quiet --depth 1 "$REPO" "$SRC"
  fi
fi

# 2. A self-signed code-signing certificate, so rebuilds keep the Accessibility permission.
if ! security find-identity -p codesigning 2>/dev/null | grep -q "\"$CERT\""; then
  say "Creating a local code-signing certificate \"$CERT\" in your login keychain"
  tmp=$(mktemp -d)
  cat > "$tmp/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CERT
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
    -days 3650 -config "$tmp/cert.cnf" >/dev/null 2>&1
  pass=$(/usr/bin/openssl rand -hex 16)
  /usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/id.p12" \
    -passout "pass:$pass" -name "$CERT" >/dev/null 2>&1
  security import "$tmp/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$pass" \
    -T /usr/bin/codesign >/dev/null || say "Couldn't import the certificate; the app will be signed ad hoc."
  rm -rf "$tmp"
fi

# 3. Build and install the app.
say "Building"
pkill -x ClaudeTouchBar 2>/dev/null || true
sh "$SRC/build.sh" >/dev/null

# 4. Hook scripts.
mkdir -p "$TB/state"
cp "$SRC/hooks/hook.sh" "$SRC/hooks/statusline.sh" "$TB/"
chmod +x "$TB/hook.sh" "$TB/statusline.sh"

# 5. Claude Code settings: add our hook to each event and tap the status line.
mkdir -p "$HOME/.claude"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
jq empty "$SETTINGS" 2>/dev/null || fail "$SETTINGS isn't valid JSON; fix it and run again."
backup="$SETTINGS.bak-touchbar-$(date +%Y%m%d%H%M%S)"
cp "$SETTINGS" "$backup"

hook="$TB/hook.sh"
tap="$TB/statusline.sh"
current=$(jq -r '.statusLine.command // empty' "$SETTINGS")
if [ -n "$current" ] && [ "$current" != "$tap" ]; then
  printf '%s\n' "$current" > "$TB/statusline-next"     # keep your status line; ours passes through to it
fi

jq --arg hook "$hook" --arg tap "$tap" '
  def ours: any(.hooks[]?; .command == $hook);
  .hooks = (.hooks // {})
  | reduce ("SessionStart","UserPromptSubmit","PreToolUse","PostToolUse","PermissionRequest","Notification",
            "PreCompact","Stop","SessionEnd","SubagentStart","SubagentStop") as $e (.;
      if any(.hooks[$e][]?; ours) then .
      else .hooks[$e] = ((.hooks[$e] // []) + [{matcher: ".*", hooks: [{type: "command", command: $hook}]}]) end)
  | .statusLine = ((.statusLine // {}) + {type: "command", command: $tap})
' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
say "Added hooks to $SETTINGS (backup: $backup)"

# 6. Start it.
open "$HOME/Applications/ClaudeTouchBar.app"
say "Installed. Two things to finish:"
echo "   1. Turn on ClaudeTouchBar in System Settings → Privacy & Security → Accessibility"
echo "      (it sends keys to your session). Only needed once; updates keep it."
echo "   2. Restart any running Claude Code sessions so they pick up the hooks."
echo "   Customise: menu bar mascot → Edit Config…"
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
