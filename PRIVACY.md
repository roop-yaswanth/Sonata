# Sonata privacy notes

These notes describe the macOS 1.6.2 build. They cover Sonata itself. Music services, macOS, GitHub and Sonos devices have their own data practices.

## Audio

When connected, Sonata routes every app using **Sonos · 7.1.4** to the selected speaker. This can include calls, notifications and other private sounds. Switch to headphones or another local output before playing private material.

The virtual driver exposes output only. This version has no microphone input or screen recording feature. It uses short in-memory buffers for encoding and network retries. Sonata does not intentionally save audio files or upload audio to a developer service.

## Network activity

Sonata uses local discovery including Bonjour and Sonos discovery messages. It reads speaker identifiers, room names, model details, network addresses, group state, volume, playback and queue information. Playback uses a temporary queue item pointing at the Mac. Sonata attempts to remove its item when it disconnects. Recovery may be delayed by a crash, network outage or queue edits.

The audio connection is **unencrypted HTTP**. The server filters requests by the chosen speaker’s IP and uses a random URL. These checks cannot guarantee confidentiality on an untrusted network. Use a trusted home network. Do not forward the listening port or post session URLs.

Sonata has no built-in advertising, analytics service, developer account requirement or automatic crash uploads. The source player and the speaker can independently use internet services.

## Permissions and local storage

| Item | Purpose |
| --- | --- |
| Administrator approval | Install or remove the Core Audio plug-in at `/Library/Audio/Plug-Ins/HAL/Sonata.driver` for all users. |
| Local Network | Find and control speakers and deliver audio to the selected one. |
| Login Keychain | Store a random local pairing credential. The installed driver receives a fingerprint. |
| Open at Login | Optionally start the menu bar app when you sign in. |

Sonata stores the explicit speaker ID in `speaker.json`, optional timing in `.video-sync`, and temporary recovery records in `.session` under `~/Library/Application Support/Sonata/`. Recovery data can include the previous audio device, speaker ID, local stream URL and queue position. Sonata normally clears recovery records on clean disconnect. Optional diagnostics can include room names, IDs, channel activity, levels and timing.

To clear local data, uninstall the driver first, quit the app and remove the Sonata support folder using Finder’s **Go → Go to Folder**. In Keychain Access, remove only the **Sonata · Local 7.1.4 output** entry for service `local.sonata.musicbridge.output` and account `local-device-v1`. Deleting the credential while the paired driver is installed can prevent reconnection. You can also revoke Local Network access in macOS settings.
