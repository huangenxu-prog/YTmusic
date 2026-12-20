#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
rev=9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
test ! -e "$root/Vendor/YTMKit"
git init -q "$temp"
git -C "$temp" fetch --depth 1 https://github.com/Visxoz/Lily-ios.git "$rev"
git -C "$temp" checkout --detach FETCH_HEAD
test "$(git -C "$temp" rev-parse HEAD)" = "$rev"
git -C "$temp" apply --check "$root/Vendor/lily-sdk26.patch"
git -C "$temp" apply "$root/Vendor/lily-sdk26.patch"
git -C "$temp" add -A Packages/YTMKit
tree="$(git -C "$temp" write-tree)"
test "$(git -C "$temp" rev-parse "$tree:Packages/YTMKit")" = b7d8233f2f07415dd7b8ff3bda21c266add8c291
cp -R "$temp/Packages/YTMKit" "$root/Vendor/YTMKit"
cp "$temp/LICENSE" "$root/Vendor/YTMKit/LICENSE"
