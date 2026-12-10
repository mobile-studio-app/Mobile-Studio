# Changelog

## Unreleased

### Games
- **On-screen controller for testing games.** The controller button in the game's bar brings up a D-pad, A, B, X, Y, Start and Select over the game (over the console, on a phone in portrait). They press keys (arrows, space, x, z, c, return, escape), which the game sees in love.keypressed and love.keyboard.isDown; hold a button to change its key. The Keys switch turns it into a gamepad (buttons and the left stick) for games that use one.

### Keep Installed
- **Other Apps: renew and update other sideloaded apps too.** Keep Installed › Other Apps lists the apps on the phone sideloaded with the same Apple ID and when they expire. Renew Now gets them fresh 7-day profiles (and Renew Automatically renews them when under 3 days are left). Update from an .ipa in Files, or from a GitHub repository's newest successful Actions build (private ones with your Source Control sign-in), signs it with your certificate and installs it over the app, keeping its data; Install an .ipa… adds a new app. A public repository's builds download even when your GitHub sign-in has expired (through nightly.link).
- **Launch with JIT** (Other Apps, tap an app): starts it under the phone's own debugger so it can compile code as it runs, for Java Minecraft in Amethyst and emulators, without StikDebug (which a free Apple ID's 3 app slots may not have room for). The first time, it downloads Apple's Developer Disk Image and installs it on the phone. On iOS 26 and later, the app asks for memory for its compiled code while it runs; Mobile Studio stays connected in the background, playing silence so iOS keeps it running, and answers until the app says it's done.
- **A signing certificate that's gone from the Keychain no longer shows as imported.** Reinstalling Mobile Studio can clear the Keychain while settings stay, so Settings showed a team but Update to Latest Build said to import the certificate. Settings now says Import Again…, and the update error explains it, with an Import Certificate… button.
- **Importing a certificate after closing the pairing file picker works**: a picked file is now told apart by what's in it, so it's no longer taken for a pairing file ("That isn't a pairing file").
- **Update to Latest Build downloads first, then asks for LocalDevVPN.** The download no longer needs LocalDevVPN on (with it on, it could fail with "A TLS error caused the secure connection to fail"); when the build is downloaded and LocalDevVPN is off, Mobile Studio keeps it and asks you to turn it on and tap Install. A failed download is tried again once, and says which server and error it was.
- **Updates download from GitHub itself.** Each build of main is also put in a "Latest build" pre-release, which Update to Latest Build downloads from; nightly.link, which can be down, is only the fallback.

## 0.4.1

### Chat
- **The agent says what it's doing before it answers**: "Loading the model…", then "Reading… 40%" while a phone model reads a long prompt, instead of a bare "Thinking…" that looked stuck.
- **Scrolling the Chat while it answers works**: scroll up to read and it stays where you are; scroll back to the end (or send a message) and it follows the answer again.

## 0.4.0

### Keep Installed
- **Mobile Studio renews its own 7-day lease.** Settings › About › Keep Installed: sign in with the Apple ID you sideload with (or take over Plume Impactor's sign-in from your computer), import a remote pairing file made once on a computer, and with LocalDevVPN on, Renew Now gets a fresh profile from Apple and installs it. Mobile Studio keeps running; nothing is reinstalled.
- **Renew Automatically** renews when under 3 days are left, when you open Mobile Studio (or in the background while LocalDevVPN stays on), and notifications remind you before the lease runs out.
- **Update to Latest Build** downloads the newest build, signs it like your copy (with the certificate from Programs from Extensions) and installs it over itself.

### AI
- **Four tiers: Nano, Light, Standard and Smart**, chosen separately for Chat, code suggestions, merge conflicts and the agent's subagents. Smart (Qwen3.5 9B) is meant for 12 GB phones. The models are new: LFM3, Qwen3.5, Gemma 4 and SmolLM3 replace the outdated ones. Cloud models are still there as an extra.
- Models that don't fit the phone's memory say so instead of crashing.
- **Context cache**: the agent's long-term memory on storage (2 GB by default, up to 10 GB). Older messages move there instead of being summarised, and the agent can look them up again.
- **Faster answers** (experimental): a small draft model guesses ahead and the chat model checks its guesses (speculative decoding).

### Chat agent
- **Tool calls work in any format** models write them in, and the agent has full file tools: create, delete, read whole files, insert at a line and more. Subagents can run on Apple Intelligence.
- **Saved chats**, kept apart from the context cache.
- **Review and undo** the agent's changes, file by file.
- **It sees and plays the running game**: it can look at the screen (with a vision model, or a cloud model) and send keys, taps and gamepad input.

### Editor
- **Edit with AI** (⌘I): describe a change to the selection and review it as a diff before accepting.
- **VS Code's context menu** on right-click, or holding a finger in one spot.
- **@-mentions** add files to a chat message, and Source Control can write the **commit message** for you.

### Fixes
- LÖVE games draw from a display link, so touches reach both the game and the app.

## 0.3.1

### Fixes
- **The chat agent answers again.** With the 4-bit cache option, Qwen models wrote nothing or nonsense (a blank reply, "--"). The option now keeps the half of the cache those models need at 8 bits. It's called **Smaller**, and fits about a third more context instead of twice as much.
- An empty answer now says so, and a model that fails partway through says it failed, instead of showing a blank reply.
- Context sizes that won't fit say how much memory there is. If iOS gives the app only part of the device's memory (some sideloading tools drop its increased memory limit), the chat settings say so.

## 0.3.0

### Git, for real
- **Git now runs on libgit2.** Projects are real `.git` repositories that any other git tool understands, and clones bring the whole history. Fetch, pull and push work over HTTPS with GitHub (your signed-in account) or any other server. For other servers, your login is asked for once and kept in the Keychain.
- Merges, reverts and cherry-picks with real conflicts and abort; reset (soft, mixed or hard); tags; several remotes; detached HEAD; blame and file history.
- **Rebase** onto a branch, with continue, skip and abort at conflicts; also pull with rebase, and merge options (no fast-forward, fast-forward only, squash).
- **Interactive rebase**: pick, reword, edit, squash, fixup, drop and reorder commits in a sheet. Open it from Source Control's Branch menu, from a commit's menu, or with `git rebase -i`.
- **Submodules**: cloned with the repository, listed, updated, added and synced.
- **Source Control**: a multi-lane Graph of every branch, with branch, remote and tag labels. Fetch and Force Push. Commits have Checkout, Create Branch/Tag Here, Cherry-Pick, Revert and Reset.
- **The merge editor** shows the common ancestor and names each side (the branch, or the commit being replayed). Its menu compares the sides and takes either side's whole file.
- The Terminal's `git` does much more: rebase, submodule, mv, blame, shortlog, describe, reflog, grep, ls-files, clean, cat-file, rev-list, ls-remote, `log --graph/-p/--stat/--format`, `diff --stat`, `status -sb`, `push --delete` and more.

### VS Code extensions
- Much more of the VS Code API works:
  - terminals (an extension's commands run in a Terminal tab), quick picks and input boxes made by extensions, open and save dialogs, and cancellable progress in the status bar
  - file operations in workspace edits, file watchers, secrets (kept in the Keychain), and read-only virtual documents
  - activation when the project contains certain files, and the Testing, Comments, Chat and Language Model namespaces (so extensions that use them start)
- **Language features from extensions**:
  - completions that bring their imports with them, and signature help as you type a call
  - folding, code lenses, semantic colouring, ⌘-click links, colour swatches with a picker, and highlights of the symbol under the cursor
  - on-type formatting and **Format Selection** (⌘K ⌘F)
  - **Go to Type Definition**, **Go to Implementations** (⌘F12) and **Go to Declaration**, and **Go to Symbol in Workspace** (⌘T)
- **Menus**:
  - editor title buttons in the tab bar (the rest under "…")
  - editor context items with a right-click
  - Explorer context items
  - file badges and colours in the Explorer
  - `when` clauses in full
  - codicons in the status bar
- Fixed: an extension could start twice when extensions changed while the editor was loading.
- Extensions that need native programs still aren't supported.

### Python
- Fixed: Python programs didn't run at all because of a mistake in the runner.
- **pip** in the Terminal (`pip install …`, `python -m pip …`) installs pure-Python packages from PyPI, and packages with native code from BeeWare's iOS index. Native modules are signed on the device with your certificate so iOS can load them.

### AI chat agent
- The agent no longer loses track of the task: the question it's working on is never dropped to make room, and compacting keeps it word for word. Its reasoning carries between tool steps, and repeated tool calls are caught.
- Only models that use tools reliably can be the agent, and Think is offered only for models that reason. Other models still chat about the open file.
- **Up to 128K context** for Qwen3 4B and Qwen2.5-Coder 7B Instruct. A new cache precision setting (4-bit) fits about twice as much.
- Suggested models: Qwen2.5-Coder 3B and 7B Instruct, and Qwen3 4B.

### Reliability
- The Node.js extension host reconnects after iOS suspends the app, instead of being reported as stopped.

## 0.2.1

### AI chat
- **Cloud models, if you want them**: Settings → AI → Cloud Models connects Chat to Anthropic, OpenAI or OpenRouter with your own API key, or to Ollama or LM Studio on your network. It's off until you add a key, and the key is kept in the Keychain. The chat lists cloud models separately and says that your messages, and the files the agent reads, go to the provider. Tools, modes, thinking and subagents work the same as with local models.
- Fixed: after using the Extensions panel, the chat sometimes couldn't be opened.

### Getting started
- The Welcome screen has a **Get Started** section: **Open Sample Game** (a small LÖVE game to play with and change), **Set Up AI Chat…**, and a tip on where the chat agent is.

### Updates
- Mobile Studio now tells you when a new version is out (it checks GitHub at most once a day), and shows what's new after you update. Settings → About also has **Check for Updates** and **What's New**.

### Accessibility and diagnostics
- VoiceOver names for the chat's controls; selected activity bar buttons and search options are announced as selected.
- The Welcome screen and What's New follow your text size.
- **Settings → Advanced → Export Diagnostics** makes one text file for bug reports: app and device details, a few settings, your extensions, crash reports, the program console and the extension host's log. It has no keys, tokens or project files.

### Behind the scenes
- The editor's browser tests now live in the repository and run before every build.

## 0.2.0

### AI chat agent
- **Chat panel** (⌃⌘I, or the chat button in the tab bar): ask about your code with Apple Intelligence or a downloaded model. Everything runs on the device.
- **An agent, not just a chat.** It reads, searches and edits files across the project, runs shell commands, runs your program and reads its console, and reads the Terminal, the Output panel and the Problems list.
- **Modes** for what it may do without asking: Manual, Edit, Auto (asks before risky commands) and Turbo. Approval cards let you allow a change once, always for the chat, or deny it.
- **Thinking**: a Think toggle makes the agent reason before it answers. Qwen3 and DeepSeek-R1 reason natively, and other models are prompted to. The reasoning shows folded above the answer.
- **Subagents** research several questions side by side. You can give them their own model and context size and choose how many run at once.
- **Context**: a meter shows how much of the context is used. `/compact` (or Compact Now) summarises the conversation, and it compacts by itself near the limit. Context sizes go up to each model's maximum that fits in memory, with an 8-bit KV cache to fit more.
- **Suggested models**: Qwen2.5-Coder 3B Instruct, Qwen3 4B and Qwen2.5-Coder 1.5B Instruct, offered in Settings → AI → Chat and in the chat's model menu.
- More models to download in Settings → Advanced → AI Models: Qwen2.5-Coder, Qwen3, Llama 3.2, Gemma 3, Phi-4 mini, DeepSeek-R1 Distill and SmolLM2.

### Editor
- Side-by-side diff editor, git blame and file history.
- GitHub pull requests: browse, review diffs and create them.
- Quick Fix light bulb, inlay hints, Peek Definition and References, and Rename Symbol.
- Live Preview for HTML pages.
- Terminal, with a VS Code-style panel: Problems, Output, Debug Console and Terminal.
- File icon themes, such as Material Icon Theme.
- iPad: a menu bar, an editor context menu, a minimap, sticky scroll, and folders from the Files app.
- Settings split into pages, plus settings.json, keybindings.json and workspace settings.
- Easier to tap: the tab bar's buttons are finger-sized on touch screens.
- The activity bar's top buttons scroll instead of running into the bottom ones, and the status bar no longer has a tall empty strip under it.

### Extensions
- Extensions with views get one activity bar button each.
- Webviews of Node.js extensions load their scripts, styles and files.
- The Node.js extension host survives misbehaving extensions and says when it stops. Extensions see macOS as the platform, and more of the VS Code API works (notebooks, fetch, newer regular expressions).
- The extension list can filter by support (full, partial, not supported), by category and by sort order.
- Extensions that ship macOS programs, such as Claude Code and Codex, are marked not supported, because iOS can't run those programs. **Install Anyway (Experimental)** installs one regardless.

### Fixes
- LÖVE functions written in Lua are no longer flagged as unknown.

## 0.1.0

The first release.
