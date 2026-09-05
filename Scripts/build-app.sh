#!/bin/bash
#
# Assemble AIRobot.app from the SwiftPM build products, sign it with a *stable* identity, give it
# an icon, and (optionally) install it to /Applications.
#
# SwiftPM produces bare executables; macOS privacy permissions are granted to a signed *app
# bundle*, so the bundle is assembled by hand: build, lay out, write Info.plist, embed the icon,
# sign, install.
#
# Why the signing identity matters more than it looks:
#   macOS grants Accessibility to a *code identity*, not to a path. An ad-hoc signature ("-") has
#   a different hash after every rebuild, so the grant is dropped and you are asked again each
#   time — and the toggle in System Settings looks "on" while pointing at a build that no longer
#   exists. A *stable* identity (a real Apple Development certificate, or a self-signed one) keeps
#   the same designated requirement across rebuilds, so the grant sticks. This script prefers a
#   stable identity automatically.
#
# Usage:
#   Scripts/build-app.sh [--debug] [--install] [--reset-permissions]
#
#     --install             also install to /Applications and the CLI/daemon to /usr/local/bin
#     --reset-permissions   clear AIRobot's stale TCC entries first (use after switching identity)
#
# Environment:
#   CODESIGN_IDENTITY   Override the signing identity. If unset, the script picks the first
#                       "Apple Development" identity in your keychain, else falls back to ad-hoc
#                       with a warning.

set -euo pipefail

cd "$(dirname "$0")/.."

CONFIGURATION="release"
INSTALL=0
RESET_PERMISSIONS=0
RESET_VOICE=0

for argument in "$@"; do
    case "$argument" in
        --debug) CONFIGURATION="debug" ;;
        --install) INSTALL=1 ;;
        --reset-permissions) RESET_PERMISSIONS=1 ;;
        --reset-voice) RESET_VOICE=1 ;;
        *) echo "unknown option: $argument" >&2; exit 2 ;;
    esac
done

# The bundle identifier is the app's identity to TCC and it NEVER changes — the Accessibility
# grant is bound to it (plus the signing certificate). The visible name is the product's:
# Aliya.AI, the assistant; AIRobot stays as the runtime underneath.
BUNDLE_ID="com.airobot.app"
APP_NAME="Aliya"
DISPLAY_NAME="Aliya.AI"
APP_DIR="build/${APP_NAME}.app"
BUILD_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"

# --- Pick a signing identity -------------------------------------------------------------------
#
# A stable one keeps the permission grant across rebuilds. Preference order:
#   1. an explicit CODESIGN_IDENTITY
#   2. the first Apple Development identity in the keychain (stable, already trusted for signing)
#   3. ad-hoc, with a loud warning that the grant will not stick.
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    AUTO_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -m1 "Apple Development" | sed -E 's/.*"(.*)"/\1/' || true)"
    if [ -n "$AUTO_IDENTITY" ]; then
        CODESIGN_IDENTITY="$AUTO_IDENTITY"
        echo "==> Using stable signing identity: $CODESIGN_IDENTITY"
    else
        CODESIGN_IDENTITY="-"
        echo "==> WARNING: no stable identity found; signing ad-hoc. The Accessibility grant"
        echo "    will be dropped on every rebuild. Create one (see the note at the end) to fix."
    fi
fi

echo "==> Building ($CONFIGURATION)"
swift build -c "$CONFIGURATION"

# --- Icon --------------------------------------------------------------------------------------
if [ ! -f "Scripts/support/AppIcon.icns" ]; then
    echo "==> Rendering the app icon"
    swiftc -O Scripts/support/make-icon.swift -o /tmp/airobot-make-icon
    /tmp/airobot-make-icon /tmp/AirobotAppIcon.iconset >/dev/null
    iconutil -c icns /tmp/AirobotAppIcon.iconset -o Scripts/support/AppIcon.icns
fi

echo "==> Laying out $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Helpers" "$APP_DIR/Contents/Resources"

cp "$BUILD_DIR/AIRobotApp" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp "Scripts/support/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# Ship the CLI, daemon and MCP server inside the bundle: they then run under the *same* code
# identity as the app and inherit the same accessibility grant instead of each needing one.
#
# They go in Contents/Helpers, not Contents/MacOS, because the default macOS filesystem is
# case-insensitive: "AIRobot" and "airobot" are the same filename there, and copying the CLI
# into MacOS would silently overwrite the app binary.
cp "$BUILD_DIR/airobot" "$APP_DIR/Contents/Helpers/airobot"
cp "$BUILD_DIR/airobotd" "$APP_DIR/Contents/Helpers/airobotd"
cp "$BUILD_DIR/airobot-mcp" "$APP_DIR/Contents/Helpers/airobot-mcp"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>       <string>${DISPLAY_NAME}</string>
    <key>CFBundleIdentifier</key>        <string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key>        <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>          <string>AppIcon</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSPrincipalClass</key>          <string>NSApplication</string>
    <key>LSApplicationCategoryType</key> <string>public.app-category.developer-tools</string>

    <!-- The Whisper transcription server lives on 127.0.0.1. Without this, App Transport
         Security silently rejects the plain-HTTP loopback call and every utterance falls back
         to a cold one-shot whisper-cli — turning a 1.3s reply into a two-minute one. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key> <true/>
    </dict>

    <key>NSMicrophoneUsageDescription</key>
    <string>AIRobot transcribes your spoken commands on this device. Audio is not sent anywhere.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>AIRobot turns your spoken commands into text, on this device.</string>
    <!-- Shown in the Automation consent prompt when an adapter drives another app through Apple
         Events. Accessibility and Screen Recording have no Info.plist key; they are granted in
         System Settings. -->
    <key>NSAppleEventsUsageDescription</key>
    <string>AIRobot controls other applications on your behalf to carry out the tasks you give it.</string>
</dict>
</plist>
PLIST

# --- Sign, inside-out --------------------------------------------------------------------------
echo "==> Signing (identity: $CODESIGN_IDENTITY)"
for helper in airobot airobotd airobot-mcp; do
    codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" --options runtime \
        "$APP_DIR/Contents/Helpers/$helper" 2>/dev/null || \
        codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_DIR/Contents/Helpers/$helper"
done
# The main app carries the microphone entitlement: under the hardened runtime, mic access is
# blocked outright without it (no prompt, no System Settings listing), which is exactly the voice
# failure it fixes. The helpers above need no such entitlement — only the GUI app records audio.
APP_ENTITLEMENTS="Scripts/support/Aliya.entitlements"
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" --options runtime \
    --entitlements "$APP_ENTITLEMENTS" "$APP_DIR" 2>/dev/null || \
    codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" \
        --entitlements "$APP_ENTITLEMENTS" "$APP_DIR"

codesign --verify --verbose=2 "$APP_DIR" 2>&1 | sed 's/^/    /'

# --- Optional TCC reset ------------------------------------------------------------------------
#
# When the signing identity changes, the old grant is bound to the old identity and shows as "on"
# while denying the new build. Clearing it makes the next grant clean. Only on request, because it
# forces a re-grant.
if [ "$RESET_PERMISSIONS" -eq 1 ]; then
    echo "==> Clearing AIRobot's TCC entries (you will re-grant once)"
    tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset ScreenCapture "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset SpeechRecognition "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset AppleEvents "$BUNDLE_ID" 2>/dev/null || true
fi

# --- Surgical voice reset ----------------------------------------------------------------------
#
# Clears ONLY the microphone and speech-recognition grants, leaving Accessibility and Screen
# Recording untouched. The right tool when voice was declined once and needs to re-prompt, but the
# hard-won Accessibility grant must not be disturbed.
if [ "$RESET_VOICE" -eq 1 ]; then
    echo "==> Clearing only the voice grants (Microphone + Speech Recognition); Accessibility and Screen Recording are left intact"
    tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset SpeechRecognition "$BUNDLE_ID" 2>/dev/null || true
fi

# --- Install -----------------------------------------------------------------------------------
if [ "$INSTALL" -eq 1 ]; then
    echo "==> Installing to /Applications/${APP_NAME}.app"
    # Replace in place so the icon and identity update; the TCC grant survives because the
    # identity is stable. The old AIRobot.app name is retired — same identity, new face.
    rm -rf "/Applications/${APP_NAME}.app" "/Applications/AIRobot.app"
    cp -R "$APP_DIR" "/Applications/${APP_NAME}.app"

    echo "==> Installing CLI, daemon and MCP server to /usr/local/bin"
    # Non-fatal: without a terminal for the password this step is skipped, and everything still
    # works from the bundle's own Helpers — the paths mcp-config prefers anyway.
    if sudo -n true 2>/dev/null; then
        sudo install -m 755 "$BUILD_DIR/airobot" "/usr/local/bin/airobot"
        sudo install -m 755 "$BUILD_DIR/airobotd" "/usr/local/bin/airobotd"
        sudo install -m 755 "$BUILD_DIR/airobot-mcp" "/usr/local/bin/airobot-mcp"
    else
        echo "    (skipped — run manually if you want them on PATH:"
        echo "     sudo install -m 755 $BUILD_DIR/{airobot,airobotd,airobot-mcp} /usr/local/bin/)"
    fi

    INSTALLED="/Applications/${APP_NAME}.app"
else
    INSTALLED="$APP_DIR"
fi

cat <<NOTE

Built and signed: $INSTALLED
Identity: $CODESIGN_IDENTITY

Open it:
  open "$INSTALLED"

Grant permissions (once — with a stable identity they survive rebuilds and reinstalls):
  System Settings ▸ Privacy & Security ▸ Accessibility ▸ enable AIRobot
  (Screen Recording too, if you want OCR / visual fallback)

If AIRobot still says "permission required" after enabling it, the grant is bound to an OLD
ad-hoc build. Clear it once and re-grant:
  Scripts/build-app.sh --install --reset-permissions
then relaunch AIRobot and enable it again. From then on it sticks.
NOTE
