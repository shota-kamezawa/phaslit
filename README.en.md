<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-app-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-app-icon-light.png">
    <img alt="Phaslit app icon" src="docs/images/phaslit-app-icon-light.png" width="128" height="128">
  </picture>
</p>

<h1 align="center">Phaslit</h1>

<p align="center">
  <strong>Bring out what you want to hear. Pull back what you don't.</strong>
</p>

<p align="center">
  <a href="README.md">日本語</a> | English
</p>

**Phaslit** (/ˈfeɪzlɪt/) is a macOS app that lets you isolate or attenuate specific parts—such as vocals, guitar, or bass—in real time from audio playing on your Mac or from local audio files. It runs smoothly and completely offline on your Mac, with no cloud processing or internet connection required.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/en/phaslit-main-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/en/phaslit-main-light.png">
    <img alt="Phaslit main window" src="docs/images/en/phaslit-main-light.png" width="860">
  </picture>
</p>

## Use Cases

- **Transcribing & learning by ear**: Bring out the part you want to study and repeat tricky phrases with playback speed control, key shifting, and A-B looping.
- **Play-along & vocal practice**: Lower the vocals or your own instrument part to create a backing track, shift the key to match your vocal range or tuning, and play or sing along without added latency.
- **Checking mix balance**: Visualize where energy sits across the stereo field from lows to highs on the 2D map, and check balance with bypass comparison and mono monitoring.

## Features

- **Intuitive isolation & attenuation (Isolate / Cut)**: Target stereo position, width, and frequency range to isolate or attenuate specific parts. Drag directly on the 2D map or start quickly from built-in presets.
- **Live input**: Process system-wide audio or audio from a specific app on your Mac in real time, including key shifting (±12 semitones). Note: For real-time listening only; recording and file export are not supported.
- **File playback**: Drag and drop local audio files to adjust playback speed, shift key (±12 semitones), and use A-B loop playback.
- **Low-latency input monitor**: Monitor audio from your microphone or audio interface alongside playback without the latency of effect processing.
- **Menu bar access**: Keeps running after you close the window, with quick controls right in the menu bar.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/en/phaslit-file-playback-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/en/phaslit-file-playback-light.png">
    <img alt="Phaslit file playback mode" src="docs/images/en/phaslit-file-playback-light.png" width="860">
  </picture>
</p>

## Installation

**Requirements**: macOS 14.2 or later (prebuilt binaries are for Apple Silicon; on Intel Macs, you can [build from source](docs/development.md))

1. Download the latest `Phaslit-vX.Y.Z-macos-arm64.zip` from [GitHub Releases](https://github.com/shota-kamezawa/phaslit/releases).
2. Double-click the ZIP archive to extract it, then move `Phaslit.app` to your Applications folder.

> [!NOTE]
> Because this app is not notarized by Apple, macOS may show a warning on first launch. Open System Settings > Privacy & Security and select "Open Anyway".
> Command-line workarounds, checksum verification, and build provenance instructions are listed on each release page.

### Required Permissions

- **For live input**: Allow Phaslit in System Settings > Privacy & Security > Screen & System Audio Recording.
- **For input monitor**: Allow Phaslit in System Settings > Privacy & Security > Microphone.

## Developer Documentation

For build instructions and design specifications, see the following documents (in Japanese):

- [docs/architecture.md](docs/architecture.md) — System architecture & DSP overview
- [docs/design.md](docs/design.md) — UI/UX design & keyboard shortcuts
- [docs/development.md](docs/development.md) — Development setup, build, and verification
- [docs/release.md](docs/release.md) — Release workflow & versioning policy
- [AGENTS.md](AGENTS.md) — Development, distribution, and IP guardrails

## License

[MIT License](LICENSE)
