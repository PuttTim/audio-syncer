# AudioSyncer

A small macOS menu bar app that gives a **Multi-Output Device** (made in Audio MIDI Setup) a working volume control.

macOS can't change the volume of a Multi-Output Device, so the volume keys do nothing. AudioSyncer catches the
volume keys and sets every output itself, using a ratio you choose:

- **MacBook speakers**: set through CoreAudio.
- **External monitor speakers**: set over DDC/CI (the display cable), since macOS has no volume control for
  HDMI/DisplayPort audio.

Example: with the ratios at MacBook 100% / monitor 30%, a volume of 50% puts the MacBook at 50% and the monitor at 15%.

## Features

- Volume up/down/mute keys (built-in keyboard and external keyboards) control both outputs together.
  Option+Shift gives fine steps, like stock macOS.
- Mute mutes both outputs.
- Shows the native macOS volume popup.
- Menu bar slider for volume, plus a slider for each output's level at 100%.
- Only takes over when the default output is an aggregate / Multi-Output Device. Otherwise the keys work as normal.
- Reapplies levels after sleep or when the monitor is reconnected.
- Optional custom global shortcuts (menu bar -> Keyboard Shortcuts).
- URL commands for Raycast, Shortcuts, etc.: `audiosyncer://up`, `audiosyncer://down`, `audiosyncer://mute`,
  `audiosyncer://set?v=40`.

## Requirements

- Apple Silicon Mac (DDC uses the Apple Silicon `IOAVService` API), macOS 13+.
- Xcode Command Line Tools (`swiftc`).
- A monitor that supports DDC/CI volume (VCP code `0x62`).

## Install

```sh
./scripts/make-signing-cert.sh   # optional, once: keeps the Accessibility permission across rebuilds
./install.sh                     # builds, installs to ~/Applications, starts at login
```

Then turn on **System Settings -> Privacy & Security -> Accessibility -> AudioSyncer**. It's needed to catch the
volume keys. The app picks up the permission without a restart.

`./install.sh --build-only` builds `build/AudioSyncer.app` without installing.

### Testing from the terminal

```sh
~/Applications/AudioSyncer.app/Contents/MacOS/AudioSyncer --read      # current MacBook / monitor levels
~/Applications/AudioSyncer.app/Contents/MacOS/AudioSyncer --set 0.5   # set volume to 50%
```

Permission status is logged to `~/Library/Logs/AudioSyncer.log`.

## Troubleshooting

- **Keys do nothing:** another app may be intercepting the volume keys first (some notch / HUD apps do).
  AudioSyncer moves itself to the front whenever an app launches. Restarting AudioSyncer also helps.
- **Permission is on but keys still don't work:** the app was re-signed with a different identity. Run
  `tccutil reset Accessibility com.local.audiosyncer`, restart the app, and grant it again.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/com.local.audiosyncer
rm -rf ~/Applications/AudioSyncer.app ~/Library/LaunchAgents/com.local.audiosyncer.plist
```
