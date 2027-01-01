# Sonata

**Play Mac audio on a Sonos Era 300 from the macOS Sound menu.** Sonata is an experimental menu bar app for Apple silicon. Keep using Apple Music, a browser or another player for playback. Use the Mac volume keys to adjust the speaker.

> **Version 1.6.2 · Apple silicon**
> This build installs a system-wide Core Audio driver. It is ad hoc signed and has not been notarized by Apple. Discovery has been verified with one physical Era 300. Multiple-room selection and installer behavior were tested with simulations. End-to-end playback on a fresh Mac still needs verification.

## Before installing

- Use an Apple silicon Mac. The app declares macOS 14 or later. Compatibility across all those releases is unverified.
- Use one standalone, ungrouped Era 300 on the same trusted local network. Stereo pairs, surrounds and grouped playback are unsupported.
- Have an administrator available. Installing or removing the driver briefly interrupts audio for everyone on the Mac. Finish calls or recordings first.
- Quit other playback on the target speaker. Start at a low volume. **All apps routed to this output can be heard in the room.**

## Install

1. [Download Sonata 1.6.2 for Apple silicon](https://github.com/roop-yaswanth/Sonata/releases/download/v1.6.2/Sonata-1.6.2-macOS-arm64.dmg). Compare its SHA-256 with the [release checksum](https://github.com/roop-yaswanth/Sonata/releases/download/v1.6.2/SHA256SUMS.txt). Open the disk image, drag **Sonata.app** to **Applications**, then eject the disk image.
2. Open Sonata. If macOS cannot verify the developer, consult [Apple’s guidance](https://support.apple.com/en-us/102445). Only use **System Settings → Privacy & Security → Open Anyway** if you have verified and trust this copy. Stop if macOS reports malware or damage. Leave Gatekeeper and other system protections enabled.
3. Approve the administrator prompt to install **Sonos · 7.1.4**. Wait for Mac audio to restart. If you cancel, use **Retry audio setup** in the menu bar.
4. Allow **Local Network** access when asked. The driver and runtime come with the app. You do not need Terminal, Python or the developer’s source folder.

## Choose a room and play

One detected Era 300 is selected automatically on first use. If Sonata finds several, choose a room. Sonata remembers your explicit choice by speaker ID. If that speaker is offline, Sonata waits for you to choose another.

1. Open **Control Center → Sound** and select **Sonos · 7.1.4**. Leave Apple Music on the Mac’s normal output. The plain **Sonos** AirPlay entry uses a different route.
2. Start playback in your app. Its volume slider adjusts the app’s level. The Mac volume keys, Sound slider and Sonata volume control adjust the speaker.

### Disconnect or switch rooms

To disconnect, choose another output in **Control Center → Sound**. While streaming, Sonata also shows **Return to Previous Output**. This switches the Mac back to its previous audio device.

To switch rooms, disconnect first. Open Sonata’s **Speaker** menu, choose another Era 300, then select **Use Sonos · 7.1.4** to reconnect. If the room is missing, choose **Speaker → Refresh Speakers**.

## What you hear

Sonata accepts up to 12 channels of decoded PCM at 48 kHz. JOCForge encodes a new Dolby Digital Plus stream with Joint Object Coding (E-AC-3 JOC). The speaker reads the stream from the Mac over local HTTP using a temporary Sonos queue entry.

This is a local network route, separate from AirPlay. It does not pass through the original Apple Music bitstream or preserve its original object metadata. Encoding is lossy. Stereo content stays stereo in the mix. A Dolby Atmos badge alone cannot establish that a particular song supplied height audio.

## Troubleshooting

| Symptom | What to try |
| --- | --- |
| No speaker listed | Check Local Network permission, Wi-Fi and **Speaker → Refresh Speakers**. Guest networks may isolate devices. |
| Speaker visible but playback fails | Stop other sources, ungroup the speaker and check that the Mac and speaker can communicate in both directions. Discovery alone does not verify playback access. |
| Sound trails video | Try **Video Sync**. The default timing hint is 1.15 seconds. Reload the video after changing it. Some players ignore the hint. |
| Driver setup fails | Confirm administrator approval. A driver paired with a different copy or account may require removal using the original app. |
| Stream interrupted | Return to the Mac speakers, check Wi-Fi and reconnect. An interrupted session may leave a temporary queue entry until recovery. |

## Uninstall

Choose **Uninstall Audio Driver…** in Sonata before deleting the app. Confirm removal and approve the administrator prompt. This removes the system-wide output, attempts to turn off Open at Login and quits Sonata. Opening the app again starts setup. Move Sonata.app to Trash to finish. See [Privacy](PRIVACY.md) for optional removal of saved settings and the local pairing key.

## About Sonata

Open **About Sonata** from the menu bar to read the privacy notes, license terms, third-party credits, release notes and this guide offline. Project links show bundled notices or a copyable address inside Sonata.

## Build from source

The full Sonata source is in `Source/`. The app and release checksums are distributed through GitHub Releases. The MIT license covers Sonata’s original code. See [third-party notices](THIRD_PARTY_NOTICES.md) for the separately licensed components.

Use an Apple silicon Mac with Xcode Command Line Tools and the [python.org macOS universal2 installer](https://www.python.org/downloads/macos/) for Python 3.13. The build expects the framework at `/Library/Frameworks/Python.framework/Versions/3.13`. Version 1.6.2 was developed with Python 3.13.17.

From the repository root, run the following command.

```sh
bash Source/build.command
```

A clean build downloads the packages listed in `Source/requirements.txt` and a prebuilt JOCForge 1.3.0 encoder. The script checks the encoder archive and executable against pinned SHA-256 hashes. It builds the app, audio helpers and driver, bundles the runtime and notices, then signs and verifies the app locally. This does not install the driver or notarize the app.

Open `Sonata.app` in the repository root to begin first-launch setup. Quit Sonata before rebuilding. The script can reuse dependencies from an existing app and replaces that app on success. Use a clean checkout to test a fresh build.

## License and support

Sonata’s original software is available under the [MIT License](LICENSE). See [third-party notices and source availability](THIRD_PARTY_NOTICES.md) for the encoder, runtime, libraries and their separate terms. Read [Privacy](PRIVACY.md) before streaming and [Security](SECURITY.md) before reporting a vulnerability.

Sonata is an independent project. Apple, Sonos and Dolby do not sponsor, endorse or certify it. Product names and marks belong to their respective owners. Use only content you are authorized to play and route.
