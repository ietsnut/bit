![Bit on Mac and iPhone](screens.png)

# Bit

Claude Code, Codex and Antigravity in one app, on your Mac and iPhone.

A background host on your Mac runs the agents over [ACP](https://agentclientprotocol.com); the Mac and iPhone apps are views of it. Agents can use your screen and your signed-in Chrome, and the iPhone has a terminal on your Mac.

## Build

```sh
brew install xcodegen node
cd src && xcodegen generate
xcodebuild -project Bit.xcodeproj -scheme BitMac -configuration Release -derivedDataPath build build
cp -R build/Build/Products/Release/Bit.app /Applications/
```

Set your own team and bundle IDs in `src/project.yml`, deploy `relay/` with `npx wrangler deploy` and point `Relay.host` in `src/Model.swift` at it. Then run the `Bit` scheme on your iPhone and scan the code on your Mac.

## Secrets

Optional, in `~/Library/Application Support/Bit/` on the Mac:

- `openai`: an OpenAI API key, for short notification summaries.
- `apns`: `<team id>/<key id>/<base64 .p8>`, for push notifications.
