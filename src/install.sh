#!/bin/zsh
# Builds Bit for the Mac as a release signed with your Developer ID, installs it in /Applications and
# restarts the host.
#
#   src/install.sh              for this Mac
#   src/install.sh --notarize   also has Apple notarize it, for a copy you give to someone else (a few minutes)
#   src/install.sh --iphone     builds the iPhone app and installs it on your iPhone (paired once, then over
#                               a cable or Wi-Fi, unlocked)
#
# A build made and installed here never needs notarizing: macOS checks that only for downloaded apps.
# Always Developer ID: its signature stays the same from build to build, so macOS keeps Bit's permissions
# (Screen Recording, Accessibility, Full Disk Access, Automation, Keychain). A development build signs
# differently, and macOS then quietly refuses them while System Settings still shows them on.
# Xcode signs and notarizes through your Xcode account, so this Mac needs no certificate or notary password.
#
# Restarting the host ends running sessions, including the one that runs this.
set -euo pipefail
cd "${0:A:h}"

quick=1
[[ ${1:-} == --notarize ]] && quick=0

team=$(awk '/DEVELOPMENT_TEAM:/ { print $2; exit }' project.yml)
label=com.mulholland.bit.host
# Each install gets its own build number, so macOS and you can tell builds apart.
build=$(date +%Y%m%d%H%M)
out=build/install
rm -rf $out
mkdir -p $out

# xcodegen through its real path: from a symlink (as Nix installs it) it can't find its platform presets and
# quietly makes a project that builds the iPhone app for the Mac and leaves Release unoptimized.
generate() {
    local xcodegen=$(whence -p xcodegen)
    ${xcodegen:A} generate --quiet
    grep -q "SDKROOT = iphoneos" Bit.xcodeproj/project.pbxproj || { echo "xcodegen made a project without its platform settings." >&2; exit 1; }
}

if [[ ${1:-} == --iphone ]]; then
    # Real iPhones only, not simulators.
    xcrun devicectl list devices --quiet --json-output $out/devices.json >/dev/null 2>&1 || true
    phones=(${(f)"$(plutil -convert json -o - $out/devices.json 2>/dev/null | python3 -c '
import json, sys
for d in json.load(sys.stdin).get("result", {}).get("devices", []):
    h = d.get("hardwareProperties", {})
    if h.get("platform") == "iOS" and h.get("reality") == "physical": print(d["identifier"])
' 2>/dev/null)"})
    if (( ! $#phones )); then
        echo "No iPhone found. Pair it once: plug it in, tap Trust, tick \"Show this iPhone when on Wi-Fi\" in Finder and turn on Developer Mode on the phone. Then keep it unlocked and on this Wi-Fi." >&2
        exit 1
    fi
    echo "Building Bit for iPhone (build $build)."
    generate
    xcodebuild -scheme Bit -configuration Release -destination generic/platform=iOS -derivedDataPath build/derived-ios \
        CURRENT_PROJECT_VERSION=$build -allowProvisioningUpdates -quiet build
    for phone in $phones; do
        echo "Installing on $phone."
        xcrun devicectl device install app --device $phone build/derived-ios/Build/Products/Release-iphoneos/Bit.app >/dev/null
    done
    echo "Installed Bit on your iPhone."
    exit 0
fi

options() {
    cat > $out/$1.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$team</string>
  <key>destination</key><string>$1</string>
</dict></plist>
EOF
}

echo "Building Bit (build $build)."
generate
xcodebuild -scheme BitMac -configuration Release -archivePath $out/Bit.xcarchive \
    -derivedDataPath build/derived CURRENT_PROJECT_VERSION=$build -allowProvisioningUpdates -quiet archive

if (( quick )); then
    options export
    xcodebuild -exportArchive -archivePath $out/Bit.xcarchive -exportOptionsPlist $out/export.plist \
        -exportPath $out -allowProvisioningUpdates -quiet
else
    echo "Sending it to Apple to notarize."
    options upload
    xcodebuild -exportArchive -archivePath $out/Bit.xcarchive -exportOptionsPlist $out/upload.plist \
        -exportPath $out/upload -allowProvisioningUpdates -quiet
    # Apple usually answers within a few minutes; the notarized app comes back with its ticket stapled.
    for i in {1..90}; do
        if xcodebuild -exportNotarizedApp -archivePath $out/Bit.xcarchive -exportPath $out >$out/notarize.log 2>&1; then
            break
        fi
        (( i == 90 )) && { cat $out/notarize.log >&2; echo "Apple hasn't notarized Bit after 30 minutes; not installing it." >&2; exit 1; }
        sleep 20
    done
fi

app=$out/Bit.app
if [[ $(codesign -dvv $app 2>&1) != *"Authority=Developer ID Application:"*"($team)"* ]]; then
    echo "The export isn't signed with your Developer ID; not installing it, so Bit keeps its permissions." >&2
    exit 1
fi
codesign --verify --deep --strict $app
if (( ! quick )); then
    xcrun stapler validate -q $app
    spctl --assess --type execute $app
fi

# An app put there by an installer or Finder copy can be root's and read-only: take it over once,
# so later installs need no password.
if [[ -e /Applications/Bit.app && ( ! -w /Applications/Bit.app || -n $(find /Applications/Bit.app ! -user $USER -print -quit) ) ]]; then
    echo "Bit.app in /Applications isn't yours; making it yours (once):"
    sudo chown -R "${USER}:admin" /Applications/Bit.app
    sudo chmod -R u+w /Applications/Bit.app
fi
rsync -a --delete $app/ /Applications/Bit.app/
codesign --verify --deep --strict /Applications/Bit.app

# Only /Applications/Bit.app may be known to macOS: a second copy (from a build folder) can be the one
# Launch Services picks, and then permissions and the host point at the wrong app.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$lsregister -dump 2>/dev/null | sed -n 's/^path: *\(.*\/Bit\.app\) (.*/\1/p' | sort -u | while read -r stray; do
    [[ $stray == /Applications/Bit.app ]] || $lsregister -u "$stray" 2>/dev/null || true
done
$lsregister -f /Applications/Bit.app
rm -rf $out

version=$(defaults read /Applications/Bit.app/Contents/Info CFBundleShortVersionString)
(( quick )) && echo "Installed Bit $version ($build), not notarized." || echo "Installed Bit $version ($build), notarized."

# The host is the app's own launch agent. A hand-made one from before would run a second host next to it: remove it.
for legacy in ~/Library/LaunchAgents/*bit.host.plist(N); do
    [[ $(/usr/libexec/PlistBuddy -c 'Print :Label' $legacy 2>/dev/null) == $label ]] && continue
    echo "Removing the old host agent ${legacy:t}."
    launchctl bootout gui/$UID $legacy 2>/dev/null || true
    rm -f $legacy
done

# macOS ties the host's launch to the exact binary it registered, so a restart alone fails for a new build
# ("spawn failed"): register it again, which loads the new one and starts it.
echo "Restarting the host."
/Applications/Bit.app/Contents/MacOS/Bit --register-host
sleep 2
if ! launchctl print gui/$UID/$label 2>/dev/null | grep -q "state = running"; then
    echo "The host didn't start: allow Bit under System Settings › General › Login Items." >&2
    exit 1
fi
