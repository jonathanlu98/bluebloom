#!/bin/zsh
# Build the app and install it into /Applications, replacing whatever Blue Bloom is there (a release or an earlier local build),
# so there is only ever one copy (launch at login needs the app at a fixed location); launch it once installed.
# The About pane marks it as a local build; with user.bazelrc it includes the private codec plugins
set -euo pipefail
cd "${0:A:h}/.."
# Build for this Mac's architecture (.bazelrc defaults to arm64); hw.optional.arm64 is also 1 in a Rosetta shell, where
# uname -m would say x86_64 although Core Audio needs an arm64 driver
if [[ $(sysctl -in hw.optional.arm64) == 1 ]]; then cpu=arm64; else cpu=x86_64; fi
# --config=release (.bazelrc): stripped binaries and Swift -Osize, as in a release; no dSYM is kept for a local install
bazel_flags=(--config=release --macos_cpus=$cpu)
bazel build $bazel_flags //App:BlueBloom
# Resolve the archive before touching the installed copy; only the .zip: with --apple_generate_dsym (e.g. from user.bazelrc) cquery also lists the dSYM bundles
app_zip=$(bazel cquery $bazel_flags --output=files //App:BlueBloom 2>/dev/null | grep -E '\.zip$' || true)
[[ $(print -r -- "$app_zip" | wc -l) -eq 1 && -f $app_zip ]] || { echo "Expected one BlueBloom .zip from bazel cquery, got: $app_zip" >&2; exit 1; }
DEST=/Applications
# First quit the running version so it hands the headphones back to macOS (the app treats SIGTERM as a normal quit)
pkill -TERM -x BlueBloom || true
for i in {1..40}; do pgrep -xq BlueBloom || break; sleep 0.5; done
# Handing the headphones back takes up to about 13 seconds. If it has not quit after 20 seconds (stuck), force kill it; otherwise the open below would only bring the old process to the front
if pgrep -xq BlueBloom; then
    echo "Old version did not quit within 20 seconds, force killing it"
    pkill -KILL -x BlueBloom || true
    sleep 1
fi
rm -rf "$DEST/Blue Bloom.app" "$DEST/BlueBloom.app"
# Earlier versions of this script installed into ~/Applications; remove that copy so it can't be launched by mistake
if [[ -d "$HOME/Applications/BlueBloom.app" ]]; then
    rm -rf "$HOME/Applications/BlueBloom.app"
    echo "Removed the old copy in ~/Applications"
fi
ditto -x -k "$app_zip" "$DEST"
# Bazel's archive gives every build the same file dates, so Launch Services would keep what it knows of the copy it saw
# before (document types, the plugin file icon): register this one over it
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/BlueBloom.app"
echo "Installed: $DEST/BlueBloom.app"
open "$DEST/BlueBloom.app"
