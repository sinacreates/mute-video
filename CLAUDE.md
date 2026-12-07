# Notes for AI coding assistants

- The whole app is `source/App.swift` (SwiftUI and AVFoundation). Build with `bash build.sh`; the app appears in the project folder.
- Building needs Apple Command Line Tools (`xcode-select --install`). MP3 also needs ffmpeg (`brew install ffmpeg`). Ask the user before installing anything.
- Test with `MUTE_DATA_DIR=<temp folder> "Mute Video.app/Contents/MacOS/MuteVideo" --selftest <video> <output folder>`.
- Never change the original video; every job writes a new file.
