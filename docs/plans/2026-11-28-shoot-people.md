# Per-person culling within a shoot

Each album starts its own Person 1, Person 2 and subsequent numbers. A group photo can belong to several people. Quality and manual corrections apply to one person's appearance in one frame. Clear cases enter Good or Bad. Ambiguous quality enters Needs review. Ambiguous identity is a separate question and is excluded from delivery until assigned.

1. Test and implement a bundled, offline face descriptor and conservative identity matching. Validate on distinct photos of known people, with different backgrounds and positions. Keep biometric data in the shoot's local session.
2. Test per-face quality, same-frame constraints, uncertain matches, correction, persistence and invalidation when inputs change. Preserve decisions for temporarily hidden subfolders.
3. Integrate a native People workspace with face previews, independent quality controls and a confirmation inbox. Check behavior in an isolated native app using public photos.
4. Export each person's Good original bundles to a fresh set of Finder folders. Check RAW+JPEG pairs, shared group photos, collisions, rollback, stale inputs and untouched source bytes. Ship via the universal macOS DMG after local tests and CI.
