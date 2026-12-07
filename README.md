# Mute Video

**One drop: hush a video, keep just its sound, or reframe it.**

A tiny Mac app for the three video chores that shouldn't need an editor. Drop a file, get a new one. Your original is never changed.

![The main window](screenshots/main.png)

Mute and MP3 sit on the same screen, so you just drop onto the one you want. Crop is a small row underneath.

- **Mute:** a copy of your video with no sound, without re-encoding the picture
- **MP3:** the sound of your video as an MP3
- **Crop:** choose an area (free, 9:16, 4:5, 1:1 or 16:9) and save a cropped copy

![Cropping a video](screenshots/crop.png)

New files are saved next to the original, or in a folder you choose. Everything happens on your Mac.

## Build it

You need macOS 13 or later and Apple's Command Line Tools.

```bash
bash build.sh
```

The app appears in the project folder.

MP3 also needs [ffmpeg](https://ffmpeg.org), which you can install with [Homebrew](https://brew.sh):

```bash
brew install ffmpeg
```

Mute and Crop work without it.

## Like it? Give it a star ⭐

If you had fun with this or it saved you some time, please consider starring it.

## Usage

© 2026 sinacreates. Free to run for your own personal use. Please don't sell or republish it.
