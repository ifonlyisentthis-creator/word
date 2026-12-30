#!/bin/sh
# Fail early with an actionable error instead of shipping unusable sign-in.
set -eu
plist="$PROJECT_DIR/Runner/GoogleService-Info.plist"
fail() { echo "error: $1 See ios/IOS_SETUP_README.md." >&2; exit 1; }
[ -f "$plist" ] || fail "Missing iOS Firebase configuration."
for key in GOOGLE_APP_ID API_KEY CLIENT_ID REVERSED_CLIENT_ID BUNDLE_ID PROJECT_ID; do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist") || fail "Missing $key."
  case "$value" in
    ''|TODO*|PLACEHOLDER*) fail "Supply a real Firebase iOS $key." ;;
  esac
done
bundle=$(/usr/libexec/PlistBuddy -c 'Print :BUNDLE_ID' "$plist")
[ "$bundle" = "$PRODUCT_BUNDLE_IDENTIFIER" ] || fail "Firebase bundle ID mismatch."
scheme=$(/usr/libexec/PlistBuddy -c 'Print :REVERSED_CLIENT_ID' "$plist")
callback=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:1:CFBundleURLSchemes:0' "$PROJECT_DIR/Runner/Info.plist")
[ "$callback" = "$scheme" ] || fail "Google callback must match REVERSED_CLIENT_ID."
