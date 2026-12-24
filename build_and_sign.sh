#!/bin/bash

# Build and package Retrace as a proper .app bundle
# This allows macOS to properly identify the app for permissions

set -e  # Exit on error

APP_NAME="Retrace"
BUNDLE_ID="io.retrace.app"
BUILD_CONFIG="release"
BUILD_DIR="$(swift build -c "$BUILD_CONFIG" --show-bin-path)"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

# ---------------------------------------------------------------------------
# Parse version from project.yml (single source of truth)
# ---------------------------------------------------------------------------
MARKETING_VERSION=$(grep 'MARKETING_VERSION' project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')
BUILD_NUMBER=$(grep 'CURRENT_PROJECT_VERSION' project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')

if [ -z "$MARKETING_VERSION" ]; then
    echo "⚠️  Could not parse MARKETING_VERSION from project.yml, using default"
    MARKETING_VERSION="0.0.0"
fi
if [ -z "$BUILD_NUMBER" ]; then
    BUILD_NUMBER="0"
fi

# ---------------------------------------------------------------------------
# Require a clean working tree so the embedded commit hash is accurate
# ---------------------------------------------------------------------------
if [ -n "$(git diff --name-only HEAD 2>/dev/null)" ]; then
    echo "INFO: Building with local uncommitted changes."
    echo "      Build metadata will use HEAD commit (local diff is not encoded)."
    echo "      Local changes:"
    git diff --stat
fi

# ---------------------------------------------------------------------------
# Collect build metadata (embedded into generated Info.plist)
# ---------------------------------------------------------------------------
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
GIT_COMMIT_FULL=$(git rev-parse HEAD 2>/dev/null || echo "unknown")
GIT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
BUILD_DATE=$(date -u +"%Y-%m-%d %H:%M:%S UTC")

# Detect fork name from the origin remote (e.g. "aculich/retrace")
REMOTE_URL=$(git remote get-url origin 2>/dev/null || true)
FORK_NAME=$(printf "%s" "$REMOTE_URL" | sed -E 's#^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)##; s#\.git$##')

echo "🔨 Building Retrace..."
./scripts/check_no_nanoseconds_sleep.sh
echo "🔨 Building Retrace v${MARKETING_VERSION} (${BUILD_CONFIG})..."
echo "   commit: ${GIT_COMMIT} (${GIT_BRANCH})"
./scripts/check_no_nanoseconds_sleep.sh
swift build -c release

if [ ! -f "$BUILD_DIR/$APP_NAME" ]; then
    echo "❌ Expected release executable not found at $BUILD_DIR/$APP_NAME"
    echo "   SwiftPM release bin path: $BUILD_DIR"
    exit 1
fi

echo "📦 Creating app bundle..."

# Create app bundle structure
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
mkdir -p "$APP_BUNDLE/Contents/Library/Helpers"
mkdir -p "$APP_BUNDLE/Contents/Library/LaunchAgents"

# Copy executable
cp "$BUILD_DIR/Retrace" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Copy the app icon (Info.plist's CFBundleIconFile is "AppIcon"); without it the Dock, Finder and in-app
# app lists show a generic icon for this bundle.
cp AppIcon.icns "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Copy bundled fonts (Source Serif 4 + IBM Plex Mono, OFL). RetraceFontRegistry registers them at launch
# from Contents/Resources/Fonts.
mkdir -p "$APP_BUNDLE/Contents/Resources/Fonts"
cp UI/Fonts/*.ttf UI/Fonts/OFL-* "$APP_BUNDLE/Contents/Resources/Fonts/"

# Copy bundled crash recovery helper assets used by the app's launch agent flow.
CRASH_RECOVERY_HELPER="$BUILD_DIR/RetraceCrashRecoveryHelper"
CRASH_RECOVERY_PLIST="UI/LaunchAgents/io.retrace.app.crash-recovery.plist"

if [ ! -f "$CRASH_RECOVERY_HELPER" ]; then
    echo "❌ Crash recovery helper not found at $CRASH_RECOVERY_HELPER"
    exit 1
fi

if [ ! -f "$CRASH_RECOVERY_PLIST" ]; then
    echo "❌ Crash recovery launch agent plist not found at $CRASH_RECOVERY_PLIST"
    exit 1
fi

cp "$CRASH_RECOVERY_HELPER" "$APP_BUNDLE/Contents/Library/Helpers/RetraceCrashRecoveryHelper"
cp "$CRASH_RECOVERY_PLIST" \
    "$APP_BUNDLE/Contents/Library/LaunchAgents/io.retrace.app.crash-recovery.plist"

# Copy the AppleScript execution helper used to query browser/Finder URLs
# without spawning /usr/bin/osascript directly (avoids a transient Dock
# icon flash - see Capture/AppleScriptHelper/main.swift).
APPLESCRIPT_HELPER="$BUILD_DIR/RetraceAppleScriptHelper"

if [ ! -f "$APPLESCRIPT_HELPER" ]; then
    echo "❌ AppleScript helper not found at $APPLESCRIPT_HELPER"
    exit 1
fi

cp "$APPLESCRIPT_HELPER" "$APP_BUNDLE/Contents/Library/Helpers/RetraceAppleScriptHelper"

# Add rpath so the app finds embedded frameworks when run from .app bundle
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true

# Copy embedded frameworks (Sparkle and any others the app links to)
for fw in Sparkle; do
    if [ -d "$BUILD_DIR/$fw.framework" ]; then
        cp -R "$BUILD_DIR/$fw.framework" "$APP_BUNDLE/Contents/Frameworks/"
    elif [ -d "$BUILD_DIR/PackageFrameworks/$fw.framework" ]; then
        cp -R "$BUILD_DIR/PackageFrameworks/$fw.framework" "$APP_BUNDLE/Contents/Frameworks/"
    fi
done

if [ ! -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]; then
    echo "❌ Expected Sparkle.framework not found in $BUILD_DIR or $BUILD_DIR/PackageFrameworks"
    exit 1
fi

# Copy vendor dynamic libraries (Whisper & Llama)
cp Vendors/whisper/lib/*.dylib "$APP_BUNDLE/Contents/Frameworks/" 2>/dev/null || true
cp Vendors/llama/lib/*.dylib "$APP_BUNDLE/Contents/Frameworks/" 2>/dev/null || true

# Copy Info.plist with variable substitution (fixes $(MARKETING_VERSION) bug)
sed -e "s/\$(MARKETING_VERSION)/$MARKETING_VERSION/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUMBER/g" \
    "UI/Info.plist" > "$APP_BUNDLE/Contents/Info.plist"

set_plist_string() {
    local key="$1"
    local value="$2"
    /usr/libexec/PlistBuddy -c "Set :$key \"$value\"" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :$key string \"$value\"" "$APP_BUNDLE/Contents/Info.plist"
}

set_plist_bool() {
    local key="$1"
    local value="$2"
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :$key bool $value" "$APP_BUNDLE/Contents/Info.plist"
}

set_plist_string "RetraceVersion" "$MARKETING_VERSION"
set_plist_string "RetraceBuildNumber" "$BUILD_NUMBER"
set_plist_string "RetraceGitCommit" "$GIT_COMMIT"
set_plist_string "RetraceGitCommitFull" "$GIT_COMMIT_FULL"
set_plist_string "RetraceGitBranch" "$GIT_BRANCH"
set_plist_string "RetraceBuildDate" "$BUILD_DATE"
set_plist_string "RetraceBuildConfig" "$BUILD_CONFIG"
set_plist_bool "RetraceIsDevBuild" "true"
set_plist_bool "SUEnableAutomaticChecks" "false"
set_plist_bool "SUAutomaticallyUpdate" "false"
set_plist_bool "SUAllowsAutomaticUpdates" "false"
set_plist_string "RetraceForkName" "$FORK_NAME"

# Create PkgInfo
echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

echo "✍️  Signing app bundle..."

# Sign with the stable local signing identity ("Retrace Dev Local") instead
# of ad-hoc: ad-hoc signatures are content-derived, so every rebuild gets a
# different code identity and macOS re-requires Screen Recording/Accessibility
# permission on every single dev build. A stable identity keeps that identity
# constant across rebuilds so TCC grants persist. This identity is local to
# each developer's machine (self-signed cert in the login keychain, trusted
# for the Code Signing policy) - see AGENTS.md's "Code Signing for Local Development" section for what it is and
# ./scripts/setup_dev_signing_identity.sh to create it (one-time per machine).
#
# This is a hard failure, not a silent ad-hoc fallback, on purpose: a silent
# fallback is exactly how permission churn crept back in before (see
# AGENTS.md). Set RETRACE_ALLOW_ADHOC_SIGN=1 to explicitly opt into
# ad-hoc signing anyway (fresh clone/CI/one-off) - it will still work, you'll
# just be back to re-granting permissions on every rebuild.
REQUIRED_SIGN_IDENTITY="${RETRACE_SIGN_IDENTITY:-Retrace Dev Local}"
IDENTITY_LINE=$(security find-identity -v -p codesigning 2>/dev/null | grep "\"$REQUIRED_SIGN_IDENTITY\"" || true)
CERT_VALID=0
if [ -n "$IDENTITY_LINE" ] && ! printf '%s' "$IDENTITY_LINE" | grep -qi "CSSMERR\|not trusted"; then
    if security find-certificate -c "$REQUIRED_SIGN_IDENTITY" -p "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null | openssl x509 -checkend 0 -noout >/dev/null 2>&1; then
        CERT_VALID=1
    fi
fi

if [ "$CERT_VALID" -eq 1 ]; then
    SIGN_IDENTITY="$REQUIRED_SIGN_IDENTITY"
elif [ "${RETRACE_ALLOW_ADHOC_SIGN:-}" = "1" ]; then
    SIGN_IDENTITY="-"
    echo "ℹ️  RETRACE_ALLOW_ADHOC_SIGN=1: signing ad-hoc."
    echo "   Permissions (Screen Recording/Accessibility) will need to be re-granted"
    echo "   after every rebuild. See AGENTS.md."
else
    echo "❌ No trusted, unexpired '$REQUIRED_SIGN_IDENTITY' signing identity found."
    echo "   Run ./scripts/setup_dev_signing_identity.sh (or --replace) to set it up, or set"
    echo "   RETRACE_ALLOW_ADHOC_SIGN=1 to explicitly accept ad-hoc signing (and the"
    echo "   permission re-grant on every rebuild that comes with it). See AGENTS.md."
    exit 1
fi

read_signing_authority() {
    codesign -dvvv "$1" 2>&1 | awk -F= '/^Authority=/{print $2; exit}'
}

enforce_signing_authority() {
    local target="$1"
    local expected_authority="$2"
    if ! codesign --verify --deep --strict "$target" 2>&1; then
        echo "❌ Code signature verification failed for: $target"
        exit 1
    fi
    if [ "$expected_authority" = "-" ]; then
        return 0
    fi
    local actual_authority
    actual_authority="$(read_signing_authority "$target")"
    if [ "$actual_authority" != "$expected_authority" ]; then
        echo "❌ Signing authority mismatch on: $target"
        echo "   Expected: Authority=$expected_authority"
        echo "   Actual:   Authority=${actual_authority:-<none/ad-hoc>}"
        exit 1
    fi
}

# Sign frameworks and dylibs first (required before signing the app)
for fw in "$APP_BUNDLE/Contents/Frameworks/"*.framework; do
    [ -d "$fw" ] && codesign --force --sign "$SIGN_IDENTITY" "$fw"
done
for lib in "$APP_BUNDLE/Contents/Frameworks/"*.dylib; do
    [ -f "$lib" ] && codesign --force --sign "$SIGN_IDENTITY" "$lib"
done

# Sign nested helper executables before the containing app.
if [ -f "$APP_BUNDLE/Contents/Library/Helpers/RetraceCrashRecoveryHelper" ]; then
    codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Library/Helpers/RetraceCrashRecoveryHelper"
fi

if [ -f "$APP_BUNDLE/Contents/Library/Helpers/RetraceAppleScriptHelper" ]; then
    codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Library/Helpers/RetraceAppleScriptHelper"
fi

# Sign the app bundle with the resolved signing identity and entitlements
codesign --force --deep --sign "$SIGN_IDENTITY" --entitlements "UI/Retrace.entitlements" "$APP_BUNDLE"

enforce_signing_authority "$APP_BUNDLE/Contents/Library/Helpers/RetraceCrashRecoveryHelper" "$SIGN_IDENTITY"
enforce_signing_authority "$APP_BUNDLE/Contents/Library/Helpers/RetraceAppleScriptHelper" "$SIGN_IDENTITY"
enforce_signing_authority "$APP_BUNDLE" "$SIGN_IDENTITY"
echo "🔒 Verified signing authority: Authority=$SIGN_IDENTITY"

echo "✅ Build complete!"
echo ""
echo "📍 App bundle location: $APP_BUNDLE"
echo "   Version: $MARKETING_VERSION ($BUILD_NUMBER) · $GIT_COMMIT"
echo ""

source "$(dirname "$0")/scripts/quit_app_gracefully.sh"

if [ "${RETRACE_SKIP_INSTALL:-}" = "1" ]; then
    echo "ℹ️  RETRACE_SKIP_INSTALL=1: skipping installation to /Applications/$APP_NAME.app."
else
    # Disarm any running/staged Sparkle auto-updaters BEFORE quitting Retrace so
    # an official Sparkle job cannot overwrite /Applications/Retrace.app on exit.
    UID_NUM="$(id -u)"
    launchctl bootout "gui/${UID_NUM}/io.retrace.app-sparkle-progress" 2>/dev/null || true
    launchctl bootout "gui/${UID_NUM}/io.retrace.app-sparkle-updater" 2>/dev/null || true
    pkill -f "io.retrace.app/org.sparkle-project.Sparkle" 2>/dev/null || true
    pkill -f "Retrace.app/Contents/Frameworks/Sparkle.framework/.*/Autoupdate" 2>/dev/null || true
    rm -rf "$HOME/Library/Caches/io.retrace.app/org.sparkle-project.Sparkle"
    defaults write "$BUNDLE_ID" SUAutomaticallyUpdate -bool false 2>/dev/null || true
    defaults write "$BUNDLE_ID" SUEnableAutomaticChecks -bool false 2>/dev/null || true
    defaults delete "$BUNDLE_ID" pendingAutoUpdateShortVersion 2>/dev/null || true
    defaults delete "$BUNDLE_ID" pendingAutoUpdateBuild 2>/dev/null || true
    defaults delete "$BUNDLE_ID" pendingAutoUpdateDownloadedAt 2>/dev/null || true

    if [ -d "/Applications/$APP_NAME.app" ]; then
        EXISTING_AUTHORITY="$(read_signing_authority "/Applications/$APP_NAME.app")"
        if [ "$SIGN_IDENTITY" != "-" ] && [ "$EXISTING_AUTHORITY" != "$SIGN_IDENTITY" ]; then
            echo "⚠️  Existing /Applications/$APP_NAME.app has foreign signing authority (${EXISTING_AUTHORITY:-<none/ad-hoc>}); wiping official/foreign-signed app and resetting crash-recovery registration..."
            launchctl bootout "gui/${UID_NUM}/io.retrace.app.crash-recovery" 2>/dev/null || true
            defaults delete "$BUNDLE_ID" crashRecoveryRegisteredBuild 2>/dev/null || true
            defaults delete "$BUNDLE_ID" crashRecoveryRegistrationAttempt 2>/dev/null || true
        else
            echo "📲 Found existing app in /Applications/, updating in place..."
            echo "   This preserves your permissions settings."
        fi
    else
        echo "📲 Installing $APP_NAME.app to /Applications/..."
    fi

    quit_running_app_gracefully "$APP_NAME"

    rm -rf "/Applications/$APP_NAME.app"
    ditto "$APP_BUNDLE" "/Applications/$APP_NAME.app"

    enforce_signing_authority "/Applications/$APP_NAME.app/Contents/Library/Helpers/RetraceCrashRecoveryHelper" "$SIGN_IDENTITY"
    enforce_signing_authority "/Applications/$APP_NAME.app/Contents/Library/Helpers/RetraceAppleScriptHelper" "$SIGN_IDENTITY"
    enforce_signing_authority "/Applications/$APP_NAME.app" "$SIGN_IDENTITY"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP_NAME.app" 2>/dev/null || true

    echo "✅ Installed & verified /Applications/$APP_NAME.app (Authority=$SIGN_IDENTITY)"
    echo "🚀 Relaunching..."
    open "/Applications/$APP_NAME.app"
fi
