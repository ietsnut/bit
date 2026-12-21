#!/bin/zsh
# Builds Bit for the Mac, signs it with your Developer ID, installs it in /Applications and restarts the host.
#
# Always Developer ID: its signature stays the same from build to build, so macOS keeps Bit's permissions
# (Full Disk Access, Screen Recording, Accessibility). A development build signs differently, and macOS
# then quietly refuses them while System Settings still shows them on. Xcode signs the export in the cloud,
# so no Developer ID certificate is needed on this Mac, only an Xcode account in the team.
#
# Restarting the host ends running sessions, including the one that runs this.
set -euo pipefail
cd "${0:A:h}"

team=$(awk '/DEVELOPMENT_TEAM:/ { print $2; exit }' project.yml)
out=build/install
rm -rf $out
mkdir -p $out
cat > $out/export.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$team</string>
  <key>destination</key><string>export</string>
</dict></plist>
EOF

xcodegen generate --quiet
xcodebuild -scheme BitMac -configuration Release -archivePath $out/Bit.xcarchive -allowProvisioningUpdates -quiet archive
xcodebuild -exportArchive -archivePath $out/Bit.xcarchive -exportOptionsPlist $out/export.plist -exportPath $out -allowProvisioningUpdates -quiet

app=$out/Bit.app
if ! codesign -dvv $app 2>&1 | grep -q "^Authority=Developer ID Application:.*($team)"; then
    echo "The export isn't signed with your Developer ID; not installing it, so Bit keeps its permissions." >&2
    exit 1
fi
codesign --verify --deep --strict $app

# An app put there by an installer or Finder copy can be root's and read-only: take it over once,
# so later installs need no password.
if [[ -e /Applications/Bit.app && ( ! -w /Applications/Bit.app || -n $(find /Applications/Bit.app ! -user $USER -print -quit) ) ]]; then
    echo "Bit.app in /Applications isn't yours; making it yours (once):"
    sudo chown -R $USER:admin /Applications/Bit.app
    sudo chmod -R u+w /Applications/Bit.app
fi
rsync -a --delete $app/ /Applications/Bit.app/
codesign --verify --deep --strict /Applications/Bit.app
echo "Installed $(defaults read /Applications/Bit.app/Contents/Info CFBundleShortVersionString 2>/dev/null || echo Bit)."

# The host runs from its LaunchAgent (the app's own, or one set up by hand); restart whichever is loaded.
labels=(${(f)"$(launchctl list | awk '$3 ~ /bit\.host$/ { print $3 }')"})
if (( ${#labels} == 0 )); then
    echo "No host is loaded; open Bit to start it."
    exit 0
fi
echo "Restarting the host (${(j:, :)labels})."
for l in $labels; do launchctl kickstart -k gui/$UID/$l; done
