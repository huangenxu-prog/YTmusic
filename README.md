# YTmusic 2.0.0 — Lily UI candidate

This branch is a reproducible source overlay, not the prior iKoda application. Reconstruct the full Lily-based project using `bash materialize.sh`. The upstream revision is pinned to 9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa, with its GPL-3.0 license and credits retained.

The original YTmusic 1.x branch experiment/dual-resolver remains untouched. This overlay applies UI changes only (four tabs, compact player, neutral home theme, existing icon, separate bundle and version, and no upstream update installer). It leaves all of Packages/YTMKit unmodified, including access restrictions, decoding, buffering and recovery. Full-screen player and other functionality remain upstream in this first candidate.

The CI builds from the reconstructed project using Xcode 27.2. No automatic release publishing; the IPA is a candidate until device testing. The inherited lily URL scheme remains shared with the original Lily app. No data migration from old YTmusic.

Upstream: https://github.com/Visxoz/Lily-ios/tree/9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa
