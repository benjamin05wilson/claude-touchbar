# ClaudeTouchBar

**Your Touch Bar becomes a control panel for Claude Code.** You can see what Claude is doing, approve tool calls, answer its questions, switch models and jump between sessions without leaving the app you're in.

![Main bar](docs/main.png)

> Unofficial community project. It isn't affiliated with or endorsed by Anthropic. Claude and Claude Code are trademarks of Anthropic.

## What it does

- **Live status.** The mascot walks while Claude works, waves when it needs you and sleeps when it's idle. The status pill shows the current tool and file, elapsed time, cost, lines changed (+/−), permission mode, the PR and its checks, and a context-window meter along the bottom.
- **Ticker.** Claude's latest message scrolls under the status, so you can follow along from another window.
- **Peek from anywhere.** In any other app, tap the mascot in the Control Strip to bring up the full bar for your sessions, as if you were in the chat. It starts on the session that needs you most, sends keys to it through tmux (or brings it forward if it isn't in tmux), lets you switch sessions from the sessions page, and ↗ jumps to it. It closes with ✕ or when you switch app. Scripts and hotkey tools can open it too: post the distributed notification `local.claudetouchbar.peek`.
- **Alerts from any app.** When any session wants approval, asks a question, finishes a plan or completes a long task, the bar pops up with buttons that act on that session.

  ![Approval alert](docs/alert.png)

- **Answer questions.** Each answer to an `AskUserQuestion` prompt gets its own button. Plans get **Approve plan** and **Keep planning**.

  ![Question](docs/question.png)

- **Every session at a glance.** Each running session gets its own animated mascot and status. Tap one to jump to it, or tap **+ New** to start another.

  ![Sessions](docs/sessions.png)

- **Model and effort picker.** Tap the model letter to choose any model, then an effort level.

  ![Models](docs/models.png)

- **Controls.** Stop (Esc), cycle the permission mode (⇧⇥), open the transcript (⌃O), run slash commands, use arrow and number keys, rewind, and your own buttons.
- **Usage limits.** Shows the busiest rate-limit window (for example `7d 23%`), turning amber at 70% and red at 90%.
- **Background work.** Shows "Waiting on 2 agents, 1 command" while subagents or background shells are still running.

## Works with

| Where Claude runs | Shows the session in front | Sends keys to sessions in the background |
|---|---|---|
| Terminal.app | ✓ exact tab | brings the tab forward first |
| iTerm2 | ✓ exact tab | brings the tab forward first |
| tmux (in any terminal) | ✓ exact pane | ✓ sends straight to the pane |
| Ghostty, Warp, kitty, WezTerm, Alacritty, VS Code and Cursor terminals | ✓ window title, else the session you used last | brings the app forward first |
| Xirp | ✓ exact chat | ✓ through tmux |

It needs a Mac with a Touch Bar on macOS 11 or later (built and tested on macOS 26) and Claude Code with hooks.

## Install

```sh
git clone https://github.com/benjamin05wilson/claude-touchbar.git
cd claude-touchbar && ./install.sh
```

The installer:
1. builds the app with `swiftc` (if Swift is missing, run `xcode-select --install`) and installs it to `~/Applications`
2. creates a self-signed certificate called **ClaudeTouchBar Local** in your login keychain and signs the app with it, so macOS keeps its Accessibility permission when you update
3. adds a hook to each Claude Code event in `~/.claude/settings.json` (after backing it up) and passes the status line through. If you already have a status line, it keeps working as before.

Then turn on **ClaudeTouchBar** in **System Settings → Privacy & Security → Accessibility**, which it needs to send keys to your session, and restart any running Claude sessions. If you use Terminal or iTerm2, macOS asks once whether it may check which tab is in front.

To update, run `./install.sh` again. To remove everything, run `./uninstall.sh` (add `--remove-cert` to delete the certificate too).

## Customise

Open the menu bar mascot and choose **Edit Config…** to edit `~/.config/claude-touchbar/config.json`. The app restarts itself when you save. Every key is optional; see [`config.example.json`](config.example.json).

```jsonc
{
  "accent": "#D97757",
  "main": ["usage", "status", "sessions", "stop", "mode", "button:Run tests", "commands", "model"],
  "buttons": [
    { "label": "Run tests", "symbol": "checkmark.seal", "send": "run the tests and fix any failures" },
    { "label": "Open folder", "symbol": "folder", "shell": "open ." }
  ],
  "commands": ["clear", "compact", "context", "review"],
  "doneAlertSeconds": 20,
  "ticker": true
}
```

## How it works

Everything stays on your Mac. Nothing is sent anywhere.

- **`hook.sh`** runs on Claude Code's hook events. It writes `~/.claude/touchbar/state/<tty>.json` with what the session is doing: the event, tool, file, permission mode, questions, and running subagents.
- **`statusline.sh`** saves the status line JSON (model, cost, context, usage limits, transcript path) next to it, then hands the same input to your own status line.
- **The app** checks `ps` and `tmux` once a second to find each `claude` process and the app it runs in, and reads the end of each transcript for background tasks and the ticker. It draws the bar with the private `NSTouchBar` system-modal API (the same one MTMR and Pock use), which takes over the whole bar. A small mascot button stays in the Control Strip.
- **Keys** reach the session you're looking at as key events (which is why it needs Accessibility) and reach background tmux sessions through `tmux send-keys`.

## Troubleshooting

- **Buttons do nothing.** Check that Accessibility is on for ClaudeTouchBar. If you built it without the certificate, macOS forgets the permission after each rebuild; running `./install.sh` fixes that.
- **The bar doesn't appear.** Restart your Claude sessions after installing, since hooks load when a session starts. Run `touch ~/.claude/touchbar/debug` and read `~/.claude/touchbar/debug.log` to see what the app finds.
- **Screenshots.** `open ~/Applications/ClaudeTouchBar.app --args --demo` (or `--demo-alert`, `--demo-question`) shows made-up sessions. `screencapture -b bar.png` captures the Touch Bar.

## Build from source

```sh
./build.sh   # swiftc → build/ClaudeTouchBar.app → ~/Applications
```

It's a single Swift file (`Sources/main.swift`) plus a header declaring the private Touch Bar methods. It doesn't need Xcode.

## License

MIT
