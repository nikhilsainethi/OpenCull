## People and culling improvements

- Open **People → Repeated faces to confirm** to inspect recurring unassigned faces together. Confirm the set as an existing or new person, or correct an individual face.
- Faces that cross the frame edge stay visible in People and in Best available comparisons. You can inspect the visible part before filing the photo.
- Paired RAW and JPEG photos use the camera JPEG for culling when it can be read. RAW editing and original-file delivery continue to use the source files.
- General and candid settings can keep an open-eyed subject looking away. Posed portraits still check camera attention.

## Install

1. Download **OpenCull-…-macOS.dmg** below. It is one universal app for Apple Silicon and Intel Macs running macOS 14 Sonoma or newer.
2. Open the DMG and drag **OpenCull** onto **Applications**.
3. The release uses ad-hoc signing. If macOS blocks the first launch, use one of these options.
   - Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to OpenCull, or
   - on macOS 14, Control-click OpenCull in Applications and choose **Open**.

Everything runs on your Mac: no account, no uploads, no API keys.

## Quick start

- Open a folder of photos (⌘O) or import from Files, Apple Photos or Google Photos downloads.
- **Hold Space** or press **⌘K** to open the aperture menu: Import, Cull, Compare, Edit, Accept suggestions and Album actions.
- P / X / U pick, reject or clear; 1–5 set stars; ⌘Z undoes.

`opencull-cli` is the optional command-line analyzer, and `release-verification.txt` lists the checks and SHA-256 checksums for this build.
