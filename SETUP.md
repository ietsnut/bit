# Setup

Running your own Bit: a Mac with macOS 26, an iPhone with iOS 26, Xcode, a paid Apple developer account and a free Cloudflare account.

## 1. Tools and agents

```sh
brew install xcodegen node
```

Install and sign in to the agents you want: [Claude Code](https://docs.claude.com/en/docs/claude-code) (`claude`), [Codex](https://github.com/openai/codex) (`codex`) and/or Antigravity (`agy`). Bit installs the ACP adapters itself on first use.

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
cd src && xcodegen generate
xcodebuild -scheme BitMac -derivedDataPath build/dd build
rsync -a --delete build/dd/Build/Products/Release/Bit.app/ /Applications/Bit.app/
open /Applications/Bit.app
```

On first launch Bit registers its background host (allow it under System Settings › General › Login Items) and asks for Screen Recording and Accessibility, which agents need to use your screen. For Chrome, turn on remote debugging at `chrome://inspect/#remote-debugging` and allow the connection when Chrome asks.

After updating the app, the host keeps running the old version until you restart it: `launchctl kickstart -k gui/$UID/<your host label>` (this ends running sessions).

## 5. iPhone

```sh
xcodebuild -scheme Bit -destination generic/platform=iOS -derivedDataPath build/ios build
xcrun devicectl device install app --device <udid> build/ios/Build/Products/Release-iphoneos/Bit.app
```

Or run the `Bit` scheme from Xcode. Open Bit on the phone and scan the pairing code from the Mac app's QR button.

## 6. Optional

In `~/Library/Application Support/Bit/` on the Mac:

- `openai`: an OpenAI API key, for short notification summaries.
- `apns`: `<team id>/<key id>/<base64 .p8 key>`, for push notifications (make the key under Certificates, IDs & Profiles › Keys, with APNs).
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
