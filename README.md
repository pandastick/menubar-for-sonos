# Menu Bar for Sonos

A small Mac menu bar app for Sonos speakers: volume sliders per room and group, saved levels, moving the music to other
rooms, and playing the Mac's own sound on the speakers.

Free to use, source available. Not affiliated with, endorsed by or connected to Sonos, Inc. "Sonos" is a trademark of
Sonos, Inc. and is used here only to say which speakers the app works with.

## What it does

- **Volume:** one slider for the group, one per room. Stereo pairs count as one room.
- **Saved levels:** save the levels of a group under a name and bring them back with one click.
- **Send to:** move what is playing to another room, to all rooms, or to a group you made yourself.
- **Play this Mac's sound:** *Music* is lossless and about 1 second behind. *Video* goes by AirPlay, so the sound matches the picture.
- **Connection check:** says which speaker does not answer. While Spotify is open, it also checks Spotify Connect.
- **More than one home:** the app shows the speakers of the network you are on, and remembers a name for each home.

There is no account and no password, and it sends nothing to the internet.

## You need

- macOS 15 or later on a Mac with Apple silicon
- Xcode, to build the app
- Apple's Command Line Tools (`xcode-select --install`): the app uses the Python that comes with them
- Sonos speakers on the same network as the Mac

## Build and install

```sh
git clone https://github.com/pandastick/menubar-for-sonos.git
cd menubar-for-sonos
./build.sh --install
```

This builds the app, puts it in `/Applications` and starts it. Look for the speaker icon in the menu bar. `./build.sh`
alone only builds. There is no ready-made download.

"Start at login" is in the … menu of the panel, and is off until you switch it on.

## Permissions

macOS asks for each of these when it is first needed.

| Permission | For |
|---|---|
| Local Network | everything: the app talks to the speakers |
| System Audio Recording | *Play this Mac's sound*, Music. The sound goes to your speakers and is not saved |
| System & App Protection Override. Older versions of macOS call it Accessibility | *Play this Mac's sound*, Video. macOS lets no app choose an AirPlay speaker, so the app opens Control Centre and presses it for you. This is a strong permission: it lets an app control your whole Mac. Everything but Video works without it |

Without your own signing certificate, every build is a new app to macOS, and it asks again. If the permission for Video looks on
but does nothing after a rebuild, remove the app from that list and add it again. To avoid this, sign with a certificate:
`SIGN_IDENTITY="<name>" ./build.sh --install`.

If the app says that no speaker answers, check that it is on under System Settings, Privacy & Security, Local Network. Keep
only one copy of the app, in `/Applications`.

## Security

- Sonos speakers do not prove who they are and use no encryption on the home network. **Use this app only on networks you trust.**
- While *Music* plays the Mac's sound, the app runs a small web server for the speakers. It listens on the address your
  Mac uses towards them, answers only the addresses of your Sonos system, and closes when you stop. The sound is not
  encrypted: someone on your network who can listen in on the traffic, or take over a speaker's address, can hear it.
- Answers from the network are treated as hostile: private addresses only, no redirects, size and time limits.
- *Video* picks the AirPlay speaker by its room name, as you would by hand. A device on your network with the same name
  could get the sound.
- Other programs on your Mac should not be able to use this app's permissions. The engine is part of the signed binary, the
  hardened runtime is on, the sound reaches the engine through a private pipe, this Mac is never accepted as a speaker, and
  the test commands that can record sound are not in a normal build.
- Limits that remain: a program on your Mac can point the app at another device that poses as a speaker; and the engine
  runs in Apple's Python, which is open to debuggers until the engine has locked them out, a moment after it starts.
- Settings are in `~/Library/Application Support/Menu Bar for Sonos/`, the log is `~/Library/Logs/Menu Bar for Sonos.log`.
  Only your user can read them. The log holds room names and local addresses: check it before you share it.

Found a hole? Please report it privately, under **Security** on the GitHub page, and not in a public issue.

## What can break

- It uses the local interface of the speakers, which Sonos does not document or promise to keep.
- Music asks macOS about its permission through private calls. Video presses buttons in Control Centre. A macOS update can
  break either one.
- One Sonos system at a time. With two on one network, the app stays with the one it found first.
- Only IPv4 home networks with private addresses (10.x, 172.16 to 172.31, 192.168.x, 169.254.x).

## How it is built

`Sources/` is the app (Swift, SwiftUI, no dependencies, no Xcode project). It only draws and captures sound.
`engine/engine.py` does everything with the speakers (Python's standard library only). The app starts it and speaks JSON
lines with it. From a terminal, `python3 engine/engine.py json` shows what the connection check sees.

```sh
python3 -m unittest discover -s tests     # engine and attack tests, against pretend speakers
./build.sh --devtools                     # a separate build with the commands below
```

The devtools build has its own app ID. Delete it after testing: its commands can record the Mac's sound,
and any program on your Mac can start them. Its commands: `--enginetest` (no speakers), `--render` (draws the panel into a
picture), `--capturetest`, and these for **real speakers**: `--selftest` (audible), `--streamtest`, `--videotest` and
`--powertest`. See `Sources/SelfTest.swift`.

## License

MIT with the [Commons Clause](LICENSE): use it, change it and share it, also at work. You may not sell it, or sell a
product or service that is mostly this app. Because of that condition it is not "open source" by the usual definition.
