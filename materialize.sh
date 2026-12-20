#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
dest="${1:-$root/lily-source}"
rev=9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa
core=8c41815f8b5e1a9bae726c7d83adaa752497603c
test ! -e "$dest" || { echo "Destination already exists: $dest" >&2; exit 1; }
git init "$dest"
git -C "$dest" remote add upstream https://github.com/Visxoz/Lily-ios.git
git -C "$dest" fetch --depth 1 upstream "$rev"
git -C "$dest" checkout --detach FETCH_HEAD
test "$(git -C "$dest" rev-parse HEAD)" = "$rev"
git -C "$dest" apply --check "$root/interface.patch"
git -C "$dest" apply "$root/interface.patch"
cp "$root/AppIcon.png" "$dest/App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
git -C "$dest" diff --exit-code -- Packages/YTMKit
test "$(git -C "$dest" rev-parse HEAD:Packages/YTMKit)" = "$core"
git -C "$dest" apply --check "$root/sdk26.patch"
git -C "$dest" apply "$root/sdk26.patch"
git -C "$dest" add -A Packages/YTMKit
coretree="$(git -C "$dest" write-tree)"
test "$(git -C "$dest" rev-parse "$coretree:Packages/YTMKit")" = 2307dce9039f5ac4a6379f50b9ce441542b706e9
echo "SDK26 compatibility tree verified: 2307dce9039f5ac4a6379f50b9ce441542b706e9"
