#!/usr/bin/env bash
# Bumps the version (1.0.N, build N), builds a release IPA, and keeps a numbered copy.
#   ./build.sh          bump patch and build
#   ./build.sh --same   rebuild without bumping
set -euo pipefail
cd "$(dirname "$0")"
export PATH=~/.local/share/swiftly/bin:$HOME/.local/bin:$PATH
plist=Support/Info.plist
pb() { python3 -c 'import plistlib,sys;p=sys.argv[1];d=plistlib.load(open(p,"rb"))
if len(sys.argv)>2:
    d["CFBundleShortVersionString"]=sys.argv[2];d["CFBundleVersion"]=sys.argv[3];plistlib.dump(d,open(p,"wb"))
print(d["CFBundleShortVersionString"],d["CFBundleVersion"])' "$@"; }
read ver build < <(pb "$plist")
if [[ "${1:-}" != "--same" ]]; then
  IFS=. read major minor patch <<<"$ver"
  patch=$((patch + 1)); build=$((build + 1))
  ver="$major.$minor.$patch"
  pb "$plist" "$ver" "$build" >/dev/null
fi
echo "Building ClipStack $ver ($build)…"
xtool dev build --ipa -c release
cp xtool/ClipStack.ipa "xtool/ClipStack-$ver.ipa"
echo "Wrote xtool/ClipStack-$ver.ipa"
