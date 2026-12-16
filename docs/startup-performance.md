# iKodaX startup performance experiment

Baseline: fcadbf4b9e9b279e3fe51a0082e515dd2c354e81 (Xcode 26 build). This branch does not replace the release branch.

Changes: coalesce persisted playback-settings writes during initialization; avoid a duplicate audio-session activation when resuming an unloaded queue; add opt-in monotonic stage timing using the existing KODA_TRACE=1 mechanism. No changes to audio source resolution, buffering, queue, crossfade, AutoMix or UI.

Validation: compare baseline and candidate on the same device/network/settings; record at least 10 cold starts and 10 warm starts, remote and cached tracks separately. Record resolveElapsed, itemPreparationElapsed, playRequestedElapsed and the existing timeControl playing event. Play-request time is not audible-start time; measure that separately. Test pause/resume, local audio, skipping, interrupted playback, EQ/AutoMix, background playback and queue restoration. Report median and p95 without assuming an improvement. Xcode build and device validation are still pending.
