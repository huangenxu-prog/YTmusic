# YTmusic 2.0.0 — Lily UI candidate

This branch is a reproducible source overlay, not the prior iKoda application. Reconstruct the full Lily-based project using `bash materialize.sh`. The upstream revision is pinned to 9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa, with its GPL-3.0 license and credits retained.

The original YTmusic 1.x branch experiment/dual-resolver remains untouched. This overlay applies UI changes only (four tabs, compact player, neutral home theme, existing icon, separate bundle and version, and no upstream update installer). Build 2 deletes foldable-specific UI and adapts the package manifest and two audio SDK interfaces to the existing upstream iOS 26 fallback. Parsing, decoding, buffering, prefetch and access restrictions remain unchanged. Full-screen player and other functionality remain upstream in this first candidate.

The CI builds from the reconstructed project using Xcode 26.6. No automatic release publishing; the IPA is a candidate until device testing. The inherited lily URL scheme remains shared with the original Lily app. No data migration from old YTmusic.

Upstream: https://github.com/Visxoz/Lily-ios/tree/9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa

Build 2: remove fold/dual-screen layout; use the original legacy audio-session and audio-graph paths when compiling with SDK 26. Requires device regression testing.

Build 3: explicit pointer and tuple types in stereo resampling avoid Xcode 26.6 type-checker diagnostic failure; the sample counts and pointer offsets are unchanged.

Build 4: capture the pending Automix hop offset explicitly before local shadowing; no meter calculation changes.

Build 5: keep model download progress in a checked Sendable reference containing the original mutex, compatible with Swift 6.2 task-group capture.

Build 6: avoid the compiler-generated Int64 actor reabstraction crash by collecting audio and other cache sizes in one structured task group. Retains parallel cache measurement and release optimizations; YTMKit tree unchanged from Build 5.

Build 7: Build 6 reproduced the same IRGen crash, so revert that cache rewrite. Work around compiler failure with single-file, unoptimized compilation for the main Lily app target only. YTMKit and the widget retain Release settings. This is a diagnostic candidate; UI performance requires device verification.
