#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="$(uname -m)"
if [[ "$ARCH" == "arm64" ]]; then
    CAMILLA_TAR="camilladsp-macos-aarch64.tar.gz"
else
    CAMILLA_TAR="camilladsp-macos-amd64.tar.gz"
fi
CAMILLA_URL="https://github.com/HEnquist/camilladsp/releases/download/v4.1.3/${CAMILLA_TAR}"

mkdir -p "$HOME/.local/bin" "$HOME/.config/camilladsp/presets" "$HOME/Applications" "$HOME/Library/LaunchAgents"

echo "==> Installing Homebrew dependencies (switchaudio-osx, blackhole-2ch, proxy-audio-device)..."
brew install switchaudio-osx
brew list --cask blackhole-2ch >/dev/null 2>&1 || brew install --cask blackhole-2ch
brew list --cask proxy-audio-device >/dev/null 2>&1 || brew install --cask proxy-audio-device

echo "==> Restarting CoreAudio so virtual audio drivers load..."
sudo killall coreaudiod || true
sleep 2

echo "==> Installing CamillaDSP v4.1.3..."
curl -fsSL "$CAMILLA_URL" -o /tmp/camilladsp.tar.gz
tar -xzf /tmp/camilladsp.tar.gz -C "$HOME/.local/bin/"
rm -f /tmp/camilladsp.tar.gz
xattr -dr com.apple.quarantine "$HOME/.local/bin/camilladsp" 2>/dev/null || true

echo "==> Configuring ProxyAudioDevice -> BlackHole 2ch as 'AFUL Performer 5+2 EQ'..."
swift - <<'SWIFT'
import CoreAudio
import Foundation

func getStringProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfStr: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr) == noErr ? (cfStr?.takeRetainedValue() as String?) : nil
}

var devAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var size: UInt32 = 0
AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &size)
var devs = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &size, &devs)

let bhUID = devs.first { getStringProperty($0, kAudioObjectPropertyName) == "BlackHole 2ch" }
    .flatMap { getStringProperty($0, kAudioDevicePropertyDeviceUID) }

var boxAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyBoxList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var boxSize: UInt32 = 0
AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &boxAddr, 0, nil, &boxSize)
var boxes = [AudioObjectID](repeating: 0, count: Int(boxSize) / MemoryLayout<AudioObjectID>.size)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &boxAddr, 0, nil, &boxSize, &boxes)
let proxyBox = boxes.first { getStringProperty($0, kAudioBoxPropertyBoxUID) == "ProxyAudioBox_UID" } ?? 0

guard let bhUID, proxyBox != 0 else {
    fputs("Error: BlackHole 2ch or ProxyAudioDevice not found.\n", stderr)
    exit(1)
}

var pid = Int32(getpid())
var idAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyIdentify, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
AudioObjectSetPropertyData(proxyBox, &idAddr, 0, nil, UInt32(MemoryLayout<Int32>.size), &pid)

var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
for cfg in ["outputDevice=\(bhUID)", "deviceName=AFUL Performer 5+2 EQ"] {
    var cfVal: CFString = cfg as CFString
    _ = withUnsafePointer(to: &cfVal) { ptr in
        AudioObjectSetPropertyData(proxyBox, &nameAddr, 0, nil, UInt32(MemoryLayout<CFString>.size), ptr)
    }
}
SWIFT

echo "==> Generating CamillaDSP presets..."
python3 "$SCRIPT_DIR/generate-camilladsp-presets.py"

echo "==> Installing iem-eq CLI and LaunchAgent..."
cp "$SCRIPT_DIR/iem-eq" "$HOME/.local/bin/iem-eq"
chmod +x "$HOME/.local/bin/iem-eq"

cat > "$HOME/Library/LaunchAgents/com.aful.iem-eq.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.aful.iem-eq</string>
    <key>ProgramArguments</key>
    <array>
        <string>$HOME/.local/bin/camilladsp</string>
        <string>-a</string>
        <string>127.0.0.1</string>
        <string>-p</string>
        <string>1234</string>
        <string>$HOME/.config/camilladsp/active.yml</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$HOME/.config/camilladsp/camilladsp.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/.config/camilladsp/camilladsp.log</string>
</dict>
</plist>
PLIST

echo "==> Building IEM EQ.app menu bar app..."
APP_DIR="$HOME/Applications/IEM EQ.app"
mkdir -p "$APP_DIR/Contents/MacOS"
cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>IEMEQ</string>
    <key>CFBundleIdentifier</key>
    <string>com.aful.iem-eq-menubar</string>
    <key>CFBundleName</key>
    <string>IEM EQ</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

launchctl bootout "gui/$(id -u)/com.aful.iem-eq-menubar" 2>/dev/null || true
rm -f "$APP_DIR/Contents/MacOS/IEMEQ"
swiftc -O -framework AppKit -framework AudioToolbox -framework CoreAudio "$SCRIPT_DIR/IEMEQMenuBar.swift" -o "$APP_DIR/Contents/MacOS/IEMEQ"
codesign --force --deep --sign - "$APP_DIR"

cat > "$HOME/Library/LaunchAgents/com.aful.iem-eq-menubar.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.aful.iem-eq-menubar</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_DIR/Contents/MacOS/IEMEQ</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
PLIST

launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.aful.iem-eq-menubar.plist"

echo "Done! Look for the headphones icon in your menu bar, or run 'iem-eq status'."
