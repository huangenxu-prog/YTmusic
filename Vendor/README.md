# Lily playback integration
Only the GPL-3.0 YTMKit package from Visxoz/Lily-ios is materialized, pinned at
9eda5d9d75fda2a9a1d7b9ab740f230d6b52f4aa, with its original license.
See https://github.com/Visxoz/Lily-ios for authorship. The SDK26 patch retains the
previously compiled compatibility fixes and adds only a non-persistent host
authorization session constructor. Run bash tools/materialize-lily-core.sh
before opening Xcode or running SwiftPM. No Lily App, views, widget or settings
screen is included.

The Koda view hierarchy is retained. LilyPlayer maps the existing controls and
models to YTMPlayback, using the original user's active YouTube session only
(no shared credentials, no new alternate source or authorization bypass).
This is an experimental candidate, not production: previous Koda offline
downloads are not yet linked to the Lily cache, and the old AutoMix badge and
animated lock-screen artwork callbacks are not yet mapped. The original player
is retained as source for regression comparison, not instantiated by the app.
Actual playback, speed, background controls, queue/duplicate handling and cache
behavior need device acceptance before release.

Host base: 7d3822785de7d22140ade734ebd0db6744c7f857 (localized YTmusic 1.0 before all VPS/Studio resolver experiments). The host discovery and page-loading sources are untouched. Only the existing modular adapter is carried over.
