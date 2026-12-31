# Tandem

Two Macs joined by a Thunderbolt cable, working as one. One Mac uses the other's screen as a
sharp, native-feeling extra display, along with its keyboard, mouse and camera, and the other is
still a Mac whenever you need it: peek through the picture to its own desktop, and drag files
back across.

It began as a way to use a 5K iMac as a Retina display for a MacBook, but either Mac can play
either part.

**[Download the latest release](../../releases/latest)**: signed and notarised, free.

**An iMac with a dead drive?** [Tandem Display for iMac](Stick/) is a USB flash drive that makes
a 27-inch 5K iMac a Tandem display without macOS: [download it](https://github.com/matthawkp/tandem/releases/tag/stick-1.0)
and copy it onto any flash drive.

## What it does

Described for the common case, a MacBook extending onto an iMac.

- **A real Retina display.** A virtual display sized to the iMac's panel, with the usual "looks
  like" resolutions in System Settings, streamed at the panel's native resolution, pixel for
  pixel. Arrangement and window positions are remembered.
- **Lossless when still.** Frames are compared on the GPU in 128×32 tiles and only changed tiles
  are sent: losslessly (LZ4) whenever the link can carry them at 60 fps. When it can't
  (full-screen video, fast scrolling), tiles that keep changing go as BC7, encoded on the
  MacBook's GPU and decoded on the iMac's at a quarter of the size, and are resent losslessly
  once they stop, so anything still is always pixel-perfect.
- **The pointer moves at once.** The iMac draws the MacBook's pointer itself, from position and
  shape messages, so moving it sends no frames.
- **The iMac's keyboard and mouse.** Click on the iMac and its keyboard and mouse control the
  MacBook across both screens; press and let go of ⌃⌥ to give them back. If the
  other Mac has none of its own, a Mac mini say, they do so as soon as it connects, with no click; Share
  Keyboard and Mouse Automatically in the iMac's settings turns that on or off for any Mac.
- **Peek through.** Hold ⌃⌥ on either Mac's keyboard and a bubble opens through the picture to
  the iMac's own desktop, following the pointer. Click, open folders and pick files through it.
  Add ⌘, or double-click the wallpaper, to step through and use the iMac, with either Mac's
  keyboard and mouse; a quick ⌃⌥ comes back.
- **Bring files across.** Drag a file or folder out of the bubble and let go on the MacBook's
  picture: it's copied over the cable into the Finder window, folder or desktop spot you let go
  on.
- **Brightness.** The iMac follows the MacBook's brightness, including auto-brightness, and the
  brightness keys change whichever screen the pointer is on.
- **True Tone and Night Shift.** The MacBook's colour adaptation is applied to the iMac's picture
  on its GPU, so the two screens match.
- **Tandem Camera.** One virtual camera for FaceTime, Zoom and Teams that shows whichever camera
  you're facing. Vision measures how head-on each camera sees your face, and it switches only when
  the other is clearly better, for a while, and not too soon after the last switch, with a short
  crossfade. Tandem does the switching; the camera extension (`Camera/`) relays it to apps.
- **Sleeps and wakes together, like a monitor.** Only the iMac's screen sleeps: a sleeping iMac
  drops off the Thunderbolt link and couldn't be woken over it. Both Macs can open Tandem at login,
  and the iMac can start up after a power cut.
- **Or lets the whole iMac sleep.** For a Mac that's always on, a Mac mini say, turn on **Sleep
  While Connected** in the iMac's settings. When the Mac mini turns its display off, the iMac's
  screen goes off with it, and 45 seconds later the iMac goes to sleep. When that is, is up to the
  Mac mini alone: **Turn display off when inactive** in its Lock Screen settings, which waits for
  videos and calls as usual. Press a key on the iMac to wake them both. The iMac stays awake while
  it shares a backup folder, copies files, plays sound or lends its camera, or while another app on
  it has asked macOS to; `~/Library/Logs/Tandem.log` there says which.
- **Updates itself, when you say so.** **Check for Updates…** in either Mac's menu finds a newer
  Tandem and installs it on that Mac, with nobody needing to be at it. The new version must be
  signed by the same developer and notarised by Apple, and if it doesn't start, the last one is
  put back. It can also check once a day; that's off until you turn it on.
- **Swap roles** from either Mac's menu, and the iMac's settings appear in the MacBook's menu.
- **Time Machine to the iMac, over the cable.** Optionally, the iMac shares a folder for the
  MacBook's Time Machine backups, with a size limit, reached by a name only the Thunderbolt link
  answers to, so backups never go over Wi-Fi. Turning it on asks for the iMac's administrator
  password once: it makes a sharing-only account for the backups and turns on File Sharing. On the
  MacBook, Tandem connects to the folder and opens Time Machine settings to choose it (macOS lets
  only apps with Full Disk Access choose it for you), where backups can also be encrypted.
- **Two Macs, one iMac.** Connect a Mac to each of the iMac's Thunderbolt ports and switch
  between them like the inputs of a monitor: ⌃⌥1 and ⌃⌥2, or ⌃⌥← and ⌃⌥→, on any of the
  keyboards, or from the Tandem menu. The Mac not shown keeps its display, so its windows stay
  put, but sends nothing until it's shown again. The iMac's keyboard and mouse follow the Mac
  shown. Each Mac keeps its number, and if the Mac shown disconnects or sleeps, the other is
  shown. The keys only switch while two Macs are connected; otherwise they're left alone.
- **Sound on the display Mac.** Turn on **Play Sound on the iMac** in the Tandem menu and the
  Mac's sound plays on the iMac's speakers while connected, about 50 ms behind, with the volume
  keys working as usual: there is one volume for both Macs, and the Sound menu shows what the
  iMac is playing through, say **iMac Headphones**. The first time, Tandem installs **Tandem
  Speakers** (a small sound driver; macOS asks for your password) and chooses it as the sound
  output. Picking AirPods or the Mac's own speakers in the Sound menu moves the sound there;
  picking Tandem Speakers brings it back. macOS shows its orange microphone dot while sound is
  being sent: Tandem records Tandem Speakers, never a microphone.

## Requirements

- Two Macs and a **Thunderbolt** cable (not a USB-C charge cable). 2014–15 5K iMacs need Apple's
  Thunderbolt 3 to Thunderbolt 2 adapter.
- The Mac you extend: macOS 14 Sonoma or later. The display Mac: macOS 12 Monterey or later (a 2014 5K iMac, which stops at Big Sur, can use [Tandem 1.5](https://github.com/matthawkp/tandem/releases/tag/v1.5)).
- Permissions, asked for at setup: Screen Recording (needed), Accessibility (keyboard, mouse,
  brightness keys, peeking), Camera (Tandem Camera), and control of the Finder (placing files
  brought across).

Install `Tandem.app` on both Macs, open it, and choose each Mac's role; it suggests one.

### A Mac with no screen of its own

For a Mac mini or other Mac that only ever shows on the iMac:

- Keep it on: in its System Settings → Energy, turn on **Prevent automatic sleeping when the
  display is off** and **Start up automatically after a power failure**. A sleeping Mac can't be
  reached over the cable. An app or `caffeinate -d` that keeps its *display* on isn't needed, and
  keeps the iMac awake too.
- To let the iMac sleep when nobody is using it, turn on **Sleep While Connected** in the iMac's
  settings, leave **Sleep iMac with Mac mini** on in Tandem's menu, and set **Turn display off when
  inactive** on the Mac mini to anything but Never.
- Leave **Open at Login** on in Tandem's menu on both Macs.
- Tandem starts once you've logged in. With FileVault on, someone has to type the password after a
  restart first: turn on Remote Login or Screen Sharing, or keep a screen to hand.

## How it's built

One universal app (Apple silicon and Intel) with two roles:

- **Extend** (`Sender/`, a menu bar app): creates the virtual display, captures it with
  ScreenCaptureKit, diffs and encodes tiles, and replays the other Mac's keyboard and mouse.
- **Display** (`Receiver/`, full screen): advertises itself over Bonjour, draws what arrives with
  Metal, and owns the peek (`Receiver/PeekSession.swift`).
- `Shared/` holds the wire protocol (`Wire.swift`: length-prefixed messages over one TCP
  connection), file transfer, permissions and the event tap.

Code in `Sender/` is marked `@available(macOS 14, *)`; the rest builds for macOS 12, and the
camera extension for 12.3.

Tandem can't go on the Mac App Store: it relies on private frameworks the store doesn't allow,
CGVirtualDisplay to create the display (there's no public API for that), DisplayServices for
brightness and CoreBrightness for True Tone.

### Security

Between the two Macs, Tandem only talks over the Thunderbolt Bridge, the cable itself: connections
from any other network, or from other apps on the same Mac, are refused. It goes on the internet
only to look for updates, on GitHub, when you ask it to or have turned on checking automatically. The link itself isn't
encrypted or authenticated, so anything plugged into the other end of the cable is trusted,
though what it sends is checked before it's used.

Tandem Camera's pictures go from Tandem to its camera extension over a port only this Mac can
reach. Apps run by the person using the Mac are turned away from it (`Sender/LocalPeer.swift`);
processes of other users on the same Mac can't be told apart from the extension, which macOS
runs as a user of its own.

## Building from source

Needs Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and an
Apple Developer account: the camera extension needs Apple-issued signing.

1. Put your team ID (developer.apple.com → Membership) in `Support/team`, and a bundle identifier
   of your own in `Support/bundle-id` (otherwise `com.example.tandem`). Both are git-ignored.
2. `./build.sh` builds `build/Tandem.app` with Apple Development signing, which runs on Macs
   registered to your team.
3. `./release.sh` signs with Developer ID, has Apple notarise it and packs `build/Tandem.dmg`;
   save the notarisation password first, as described at its top.

`Tools/make-icons.sh` draws the icon; `Tools/bc7check.sh <image>` measures BC7 quality and speed.

### Testing without a second Mac

```sh
TANDEM_DEBUG=1 TANDEM_HASH_ALL=1 build/Tandem.app/Contents/MacOS/Tandem --windowed 5120x2880 --port 51600 &
TANDEM_DEBUG=1 build/Tandem.app/Contents/MacOS/Tandem --synthetic --host 127.0.0.1 --port 51600
```

`--synthetic` streams a moving test pattern instead of capturing the screen; `--windowed` runs the
display in a window (and accepts local connections). With `TANDEM_DEBUG`, both sides log image
hashes. More switches for the extending side:

- `TANDEM_NOISE=1`: full-screen incompressible noise, the worst case.
- `TANDEM_LINK_GBIT=2`: pretend the link is that fast, to force BC7.
- `TANDEM_STILL_AFTER=120`: freeze the pattern after that many frames; both sides' hashes for the
  sharp frame should then match.
- `TANDEM_STRESS=1`: resend the whole frame every time.
- `TANDEM_CHECK_DIFF=1` / `TANDEM_CPU_DIFF=1`: check, or replace, the GPU tile comparison on the
  CPU.

Logs are in `~/Library/Logs/Tandem.log`, with the run before in `Tandem.previous.log`.

### Tests

```sh
xcodebuild test -project Tandem.xcodeproj -scheme TandemTests -destination platform=macOS
```

`Tests/` covers what needs no second Mac: the messages that cross the cable, and a picture going
through the encoder and out of the renderer pixel for pixel. They're signed to run locally, so
they need no developer account (`Tools/update-test.sh`, which tries real updates with signed copies,
does; generate the project first: `xcodegen generate`, with
`TANDEM_TEAM` and `TANDEM_BUNDLE_ID` set as `build.sh` does).

## Licence

MIT: see [LICENSE](LICENSE).
