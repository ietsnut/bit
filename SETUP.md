# Setup

Running your own Bit: a Mac with macOS 26, an iPhone with iOS 26, Xcode, a paid Apple developer account and a free Cloudflare account.

## 1. Tools and agents

```sh
brew install xcodegen node
```

Install and sign in to the agents you want: [Claude Code](https://docs.claude.com/en/docs/claude-code) (`claude`), [Codex](https://github.com/openai/codex) (`codex`) and/or Antigravity (`agy`). Bit installs the ACP adapters itself on first use.

Bit installs [Pi](https://pi.dev) too; it only needs a model. Put your provider in `~/.pi/agent/models.json` (unless Pi knows it already), its key in `~/.pi/agent/auth.json`, and in `~/.pi/agent/settings.json` the `defaultProvider` and `defaultModel`, plus `"quietStartup": true` to keep Pi's startup text out of your chats. For [abliteration.ai](https://docs.abliteration.ai/integrations/pi.md), for example, that is `abliteration` and `arlen-1`.

## 2. Make it yours

Replace the `com.mulholland` IDs with your own:

- `src/project.yml`: `DEVELOPMENT_TEAM`, `bundleIdPrefix` and every `PRODUCT_BUNDLE_IDENTIFIER`.
- `src/*.entitlements` and `src/Model.swift`: the app group `group.com.mulholland.bit`.
- `src/com.mulholland.bit.host.plist`: rename it and its `Label`, and update the name in `src/project.yml` and `src/Local.swift`.
- `src/Host.swift`: the `apns-topic` (your iPhone app's bundle ID).

## 3. Relay

The relay pairs your Mac with your phones and only forwards end-to-end encrypted bytes.

```sh
cd relay && npx wrangler deploy
```

Put the worker's host name (`bit-relay.<you>.workers.dev`) in `Relay.host` in `src/Model.swift`.

## 4. Mac

```sh
src/install.sh
```

Run it again after every change. It builds a release of Bit, signs it with your Developer ID through Xcode (no certificate needed on the Mac), installs it in `/Applications`, restarts the host and makes sure no other copy of Bit is registered with macOS. A Developer ID signature stays the same from build to build, so macOS keeps Bit's permissions. A development build (`xcodebuild build`, or Run in Xcode) signs differently, and macOS then quietly refuses them, though System Settings still shows them on. So always install with the script.

A copy you build and install yourself needs no notarization. To give one to someone else, run `src/install.sh --notarize`: Xcode has Apple notarize it and staples the ticket, using your Xcode account.

On first launch Bit registers its background host (allow it under System Settings › General › Login Items) and asks for Screen Recording and Accessibility, which agents need to use your screen. Give it Full Disk Access too, or macOS asks each time an agent opens a new folder such as Desktop or Documents. Agents that script apps through `osascript` make macOS ask once per app under Automation. For Chrome, turn on remote debugging at `chrome://inspect/#remote-debugging`. Chrome asks you to allow the connection once each time the host starts.

Restarting the host ends running sessions.

## 5. iPhone

Pair the phone once: plug it in, tap Trust, tick "Show this iPhone when on Wi-Fi" in Finder, and turn on Settings › Privacy & Security › Developer Mode on the phone. Then, over a cable or Wi-Fi with the phone unlocked:

```sh
src/install.sh --iphone
```

Open Bit on the phone and scan the pairing code from the Mac app's QR button.

## 6. Optional

In `~/Library/Application Support/Bit/` on the Mac:

- `openai`: an OpenAI API key, for short notification summaries.
- `apns`: `<team id>/<key id>/<base64 .p8 key>`, for push notifications and for the Live Activity to start and update while Bit is closed (make the key under Certificates, IDs & Profiles › Keys, with APNs).
- `mcp.json`: remote MCP servers for every agent. The host signs in to each one once and hands every session a fresh token, so agents never sign in themselves:

  ```json
  {
    "core": { "url": "https://example.com/mcp", "agents": ["codex", "antigravity"] },
    "slack": { "url": "https://mcp.slack.com/mcp", "client": "<client id>", "secret": "<client secret>" },
    "gmail": { "url": "https://gmailmcp.googleapis.com/mcp/v1", "client": "<client id>", "secret": "<client secret>",
               "scopes": "https://www.googleapis.com/auth/gmail.modify" }
  }
  ```

  Leave out `agents` to give a server to every agent. Claude Code already has your claude.ai connectors, so leave Claude out of any it has. The first time an agent uses a server, Bit opens your browser so you can sign in. Each session gets the server's tools with your next message. Servers that let apps register themselves need only a `url`. For Slack and Google, make an OAuth client of your own: a Slack app with `http://127.0.0.1:47825/callback` as its redirect URL, or a Google Cloud *Desktop app* client in a project with the Gmail API turned on. Tokens are kept in `grants/`; delete a server's file to sign in again.
- `instructions`: text every agent gets on top of its own system prompt, such as how to reply. Agents that don't take a system prompt over ACP get it at the start of each session's first message instead. Sessions pick up a change as they start, or with your next message.
