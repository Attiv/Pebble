#!/bin/sh
# Single public iOS identifier, shared by the registered URL scheme and Dart AOT.
set -eu
p=${PEBBLE_GOOGLE_IOS_CLIENT_PREFIX:-}
valid=false
if printf '%s\n' "$p" | /usr/bin/grep -Eq '^[0-9]+-[a-z0-9]+$' && ! printf '%s' "$p" | /usr/bin/grep -q '[^a-z0-9-]'; then valid=true; fi
case "$p" in *'
'*) valid=false;; esac
if [ "$valid" != true ]; then
  case "${PLATFORM_NAME:-}:${CONFIGURATION:-}" in
    iphoneos:Release*|iphoneos:Profile*) echo "error: Configure the public Google iOS OAuth client for Pebble before a device release. See ios/GOOGLE_OAUTH.md." >&2; exit 1;;
  esac
  p=unconfigured
fi
# Do not allow the AOT binary to receive a different value from Info.plist.
for entry in $(printf '%s' "${DART_DEFINES:-}" | tr ',' ' '); do
  case "$(printf '%s' "$entry" | /usr/bin/base64 -D 2>/dev/null || :)" in
    PEBBLE_GOOGLE_IOS_CLIENT_PREFIX=*) echo "error: Set the Google iOS client via Xcode, not --dart-define." >&2; exit 1;;
  esac
done
encoded=$(printf '%s' "PEBBLE_GOOGLE_IOS_CLIENT_PREFIX=$p" | /usr/bin/base64 | tr -d '\n')
export DART_DEFINES="${DART_DEFINES:+$DART_DEFINES,}$encoded"
exec /bin/sh "$FLUTTER_ROOT/packages/flutter_tools/bin/xcode_backend.sh" build
