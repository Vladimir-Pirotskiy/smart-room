<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="Smart Room icon: a warm light bulb on a violet tile">
</p>

<h1 align="center">Smart Room</h1>

<p align="center">
  A macOS app that runs the lights of one room over the local network and Bluetooth.<br>
  WiZ bulbs, Yeelight strips and a Bluetooth studio light, presets, two-light colour scenes, keyboard control,<br>
  and a Spotify scene that takes its colours from the album cover and moves with the beat.
</p>

<p align="center">
  <a href="https://github.com/Vladimir-Pirotskiy/smart-room/actions/workflows/build.yml"><img src="https://github.com/Vladimir-Pirotskiy/smart-room/actions/workflows/build.yml/badge.svg" alt="Build"></a>
</p>

<p align="center">
  <a href="#what-it-does">What it does</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="#keyboard">Keyboard</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#limitations">Limitations</a>
</p>

<p align="center">
  <img src="docs/hero.png" width="920" alt="Three captures of the Smart Room window, each tinted by the lights: warm white for the Day preset, magenta for the Spotify scene with its colour set and show settings open, violet for the Deep Violet scene">
</p>

<p align="center"><sub>The window takes the colour the lights are showing. Left to right: the Day preset, the Spotify scene with its colours and kind of show, the Deep Violet scene.</sub></p>

The vendor apps each control one brand, live on the phone, and go through the cloud. This app sits in the menu bar of the Mac you are already working on, talks to the lamps directly (UDP for WiZ, TCP for Yeelight), and treats the room as one thing: one key press changes every light, and a scene gives each light its own part instead of the same colour twice.

No account, no cloud, no API key. Nothing leaves the local network except the download of the album cover from the address Spotify itself reports.

## What it does

- **Finds the lights by itself.** WiZ lamps answer a broadcast on UDP 38899, Yeelight lamps a search on UDP 1982. Addresses are never stored; a lamp that gets a new one from DHCP is found again.
- **Studio lights with a Bluetooth remote.** A white studio light that only listens to its remote (tested: Yongeer SL-300Pro) is added by pressing one button on the remote. From then on the Mac speaks to it as that remote does, and a press on the remote shows up on the light's card. Its card has brightness, white and four slow scenes in white.
- **Presets for the whole room.** Day, Focus, Evening, Movie, Night, Dream: brightness and colour temperature (or a flow) for every light at once.
- **Scenes for all lights together.** Eleven slow colour flows written for two lights, driven from one shared clock, so the lights drift apart, cross and meet again instead of mirroring each other.
- **Per-light control.** Brightness, white from warm to cool, colour, softness, flow speed, the lamp's built-in scenes (WiZ), blink to find out which lamp is which.
- **Keyboard from any app.** Global shortcuts, a number-pad mode toggled by the Clear key, and a Karabiner-Elements rule that puts the lights on F13–F19.
- **Menu bar.** Left click opens a compact panel, right click a menu with the presets and scenes.
- **On at sunset, off at sunrise.** Worked out on the Mac from its time zone; no location permission and no network.
- **Spotify scene.** The lights take four colours from the cover of the track playing in the Spotify desktop app, and, if you allow it, move with the music the Mac is playing, in one of four kinds of show (Atmosphere, Wave, Pulse, Club), each at three strengths.

<p align="center">
  <img src="docs/controls.png" width="720" alt="The menu bar panel with brightness, presets and scenes; the card of one light with brightness, white, colour, flows, softness and speed; the Keyboard Shortcuts sheet with its F13 to F19 and number-pad columns">
</p>

<p align="center"><sub>The menu bar panel, the card of one light, and the keyboard sheet.</sub></p>

## What is in the repo

| Path | Purpose |
|---|---|
| `Sources/SmartRoom/LightStore.swift` | The state of every light, the command queue, the flow clock, the beat show. |
| `Sources/SmartRoom/Light.swift` | Light model, colour maths, presets, flows and scenes. |
| `Sources/SmartRoom/WizTransport.swift`, `UDPSocket.swift` | WiZ local protocol: JSON datagrams on UDP 38899. |
| `Sources/SmartRoom/Yeelight.swift` | Yeelight LAN control: search on UDP 1982, JSON lines on TCP 55443, and a budget that keeps under the lamp's command quota. |
| `Sources/SmartRoom/StudioLight.swift` | Bluetooth studio light: the remote's packet format (whitening, signature, checksum), sending it as a list of service UUIDs, learning and mirroring the remote. |
| `Sources/SmartRoom/Spotify.swift` | Asks the Spotify desktop app what is playing (AppleScript) and takes a palette from the cover. |
| `Sources/SmartRoom/Beat.swift` | System audio tap; kick, snare, tempo and drop detection; the four show modes and their three strengths. |
| `Sources/SmartRoom/SunSchedule.swift` | Sunrise and sunset from the system's time zone table. |
| `Sources/SmartRoom/RoomView.swift`, `CompactView.swift`, `Shortcuts.swift` | The window, the menu bar panel, the shortcuts sheet (SwiftUI). |
| `Sources/SmartRoom/KeyboardControl.swift`, `GlobalHotKeys.swift` | Global shortcuts and the number-pad mode (Carbon hot keys). |
| `Sources/SmartRoom/StatusItem.swift`, `MenuBarIcon.swift`, `DockPresence.swift` | Menu bar item and Dock behaviour. |
| `Resources/karabiner/smart-room.json` | Karabiner-Elements rule: F13–F19 and the Clear key. |
| `Resources/icon/` | Script and Swift source that draw the app icon. |
| `build.sh` | Builds the Swift package and wraps it into `build/Smart Room.app`; with `--install`, also into `/Applications`. |

One Swift package, one executable target, about 5,000 lines, no dependencies outside the system frameworks.

## Quickstart

Built for macOS 26 or later (the package's minimum target) and tested on 27.2. Needs a Swift toolchain. The Xcode Command Line Tools are enough; Xcode itself is not required.

```sh
git clone https://github.com/Vladimir-Pirotskiy/smart-room.git
cd smart-room
./build.sh --install    # builds, copies the app to /Applications and opens it
```

Without `--install` the app stays in `build/Smart Room.app`; open it from there.

On the lamps:

- **WiZ**: the lamp has to be on the same network as the Mac. If it is not found, check that local communication is allowed in the WiZ app's settings.
- **Yeelight**: switch on **LAN Control** for the lamp in the Yeelight app.
- **Studio light**: click **Add a studio light with a Bluetooth remote…** at the bottom of the window and press any button on the light's remote within a minute, close to the Mac.

macOS asks for up to four permissions, each the first time it is needed:

| Permission | Why | Without it |
|---|---|---|
| Local network | Finding and controlling the lamps. | Nothing works. |
| Automation → Spotify | Reading what is playing. | No Spotify scene. |
| Bluetooth | Talking to a studio light and hearing its remote. Asked only once a studio light is added. | No studio light. |
| System audio recording | Hearing the beat. Nothing is recorded or kept. | The Spotify scene glides through the cover's colours without reacting to the beat. |

The app is signed ad hoc, so macOS may ask for these again after a rebuild.

To check from a terminal that the lamps are reachable, without opening the window:

```sh
"build/Smart Room.app/Contents/MacOS/SmartRoom" --scan
```

## Keyboard

Global shortcuts, while the app is running:

| Keys | Action |
|---|---|
| ⌃⌥⌘ L | All lights on / off |
| ⌃⌥⌘ = and ⌃⌥⌘ − | Brighter / dimmer by 10% |
| ⌃⌥⌘ ] and ⌃⌥⌘ [ | Next / previous mood: the presets, then the scenes, round and round |
| ⌃⌥⌘ 1 … 6 | Day, Focus, Evening, Movie, Night, Dream |
| ⌃⌥⌘ 7, 8, 9 | Duet, Bloom, Ruby |
| ⌃⌥⌘ 0, or the Clear key | Number-pad mode: the pad controls the lights instead of typing digits |

In number-pad mode `0` switches the lights, `−` and `+` dim and brighten, `/` and `*` step through the moods, and `1` … `9` pick Day … Ruby.

A shortcut another app already owns is marked "shortcut taken by another app" in the app's menu.

For a keyboard with F13–F19, `Resources/karabiner/smart-room.json` is a Karabiner-Elements rule that maps those keys to the shortcuts above and makes the Clear key a dependable toggle for the number-pad mode. Copy it to `~/.config/karabiner/assets/complex_modifications/` and enable it in Karabiner-Elements → Complex Modifications.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/signal-path-dark.png">
  <img src="docs/signal-path-light.png" width="100%" alt="Signal path. On the Mac, four inputs feed the app: the Spotify desktop app, the sound output, the keyboard and the clock. The app sends steps to the WiZ bulb on UDP 38899 four times a second and a target to the Yeelight strip on TCP 55443 every two seconds, all inside the local network. The only request that leaves it is the cover picture.">
</picture>

**Flows.** A flow is a list of hues and a time per hue. Each running flow has one clock; each light has a place on it. A WiZ lamp is stepped four times a second with unacknowledged `setPilot` datagrams. A Yeelight lamp accepts too few commands for that, so it gets a target every two seconds and does the gliding itself (`set_rgb … smooth 2000`). Colours are blended the short way round the hue wheel, so a move from violet to red goes through pink and not through grey.

**Studio light.** The lamp's remote broadcasts Bluetooth adverts in the format of the "FanLamp / LampSmart" family (described publicly by the [ha-ble-adv](https://github.com/NicoIIT/ha-ble-adv) project): service data of UUID `F008` with the remote's id, a press counter, a command and three arguments, whitened, signed with AES and closed with a CRC (macOS reports that UUID byte-swapped, as `08F0`). CoreBluetooth lets a Mac advertise only a list of service UUIDs, so each packet goes out as thirteen 16-bit UUIDs whose bytes land on air in the order the lamp reads. The lamp takes commands `0x10` on, `0x11` off and `0x21` with the cold and warm LED levels. A command is held on air for a fifth of a second (half a second for on and off), so the lamp follows about five changes a second; the last state is sent once more a second after it settles, since nothing tells whether it arrived. It is white only, so it takes part in the presets (brightness and colour temperature), keeps its white in the colour flows and the scenes for all lights, and has four scenes of its own that move only brightness and white: Breathe, Candle, Drift and Sunrise. Steps go out only when an LED level changes, one level at a time, at most five a second. In the Spotify scene a studio light in white lifts its brightness a little on each beat in the Pulse and Club modes, and up to half as much again on a drop.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/scenes-dark.png">
  <img src="docs/scenes-light.png" width="100%" alt="The eleven scenes written for two lights. For each scene two colour bars show one loop, the first light above the second: Duet 80 s, Bloom 60 s, Ruby 54 s, Deep Red 56 s, Deep Violet 56 s, Twilight 72 s at 25% brightness, Horizon 66 s, Lagoon 48 s, Ember 42 s, Polar 60 s, Sorbet 44 s.">
</picture>

**Spotify scene.** While a lit lamp is in the scene, the app asks the Spotify desktop app every two seconds for the player state and the cover address, and also listens for Spotify's playback notification. The cover is reduced to exactly four saturated hues that are at least 40° apart; a cover with no colour in it gives a warm amber palette. A new palette fades in over three seconds. Paused music stops the flow clock.

**Beat.** The Spotify Web API no longer gives audio analysis to newly registered apps, and neither Connect nor Jam carries rhythm, so the app listens instead: a Core Audio process tap on the Mac's output, mixed to mono.

- *Kicks*: energy below about 120 Hz in 10 ms hops, a fast average against a slow one.
- *Pulse*: autocorrelation of the last eight seconds of onsets, between 60 and 220 beats a minute, refined on four beats at once, held with hysteresis in both tempo and place in the bar so that syncopated music does not make the grid jump.
- *Timing*: each beat is announced 100 ms early, and the lights are delayed by the output device's own latency (the Bluetooth output it was tested with reports 160 ms), so that the light arrives with the sound and not with the samples. A slider covers what cannot be measured.
- *Snare*: the part of the sound above about 2.5 kHz, well over its recent level for three hops (30 ms) running, and larger than the usual such burst (1.2, 1.1 or 0.9 times, by the strength). A snare or a clap rings that long; the click of a kick drum and most hi-hats do not.
- *Drop*: either the kicks return after 3.5 seconds without any, or the sound is suddenly 1.8 times louder than the last seconds, which were quiet for this song. At most one in 12 seconds.
- *The show* has a mode (its character) and a strength (Soft, Medium, Strong):

  | Mode | Bulb | Strip | Studio light |
  |---|---|---|---|
  | **Atmosphere** | No beat. Brightness and the pace of the colours follow how loud the song is against itself. | Drifts with the flow; its brightness follows the song. | Steady. |
  | **Wave** | Steady brightness; the colour moves on once a bar, every second beat or every beat. | A new colour every bar or two. | Steady. |
  | **Pulse** | Swells on every beat and falls back, its colour moving on. | A new colour every bar or two. | Lifts 5, 10 or 20 % on each beat. |
  | **Club** | From dim to full on every kick, each in the next colour; white on the snare. In Medium and Strong the rest between kicks goes darker than the lamp's lowest brightness, by dimming the colour itself. | Flashes on every kick too, in its music mode (below). | Lifts 10, 20 or 40 % on each kick. |

  Club plays in pure colour: it caps the softness of a light at 50, 25 or 0 % while the show runs, and in its Strong strength a drop opens with three flashes of white in about a second (2.5 a second, under the three a second that photosensitivity guidance allows).

  The colours are the four of the cover, one of four ready sets (Neon, Fire, Ice, Contrast), or four of your own. A studio light has a part of its own: still, with the show, or a lift of 8, 20 or 40 % on every beat whatever the mode.

  On a drop every light jumps towards full brightness and falls back within a second or two, and the colours skip ahead (not in the Soft strength of Atmosphere, Wave and Pulse). Without a beat for a few seconds the lights return to the brightness they were given.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/beat-timing-dark.png">
  <img src="docs/beat-timing-light.png" width="100%" alt="Timing of one beat with the tested Bluetooth output. The app calls the beat 100 ms before it is in the samples, holds the command for the 160 ms the output reports, so it leaves the Mac at +60 ms. The sound reaches the ears at +160 ms, and the lamp is meant to show the beat at the same moment; how long the lamp takes was not measured.">
</picture>

The brightness the user chose is kept on disk while the show runs, and restored on quit and on the next launch, so a swell is never mistaken for a setting.

## Development

```sh
./build.sh                                              # release build and app bundle
./build.sh --install                                    # the same, then replace and open /Applications/Smart Room.app
swift build                                             # debug build of the executable
SMARTROOM_TRACE=1 "build/Smart Room.app/Contents/MacOS/SmartRoom"   # log every packet and beat to stderr
open --env SMARTROOM_HIDE_TRACK=1 "build/Smart Room.app"   # leave the track's name out of the window, for captures
```

Command-line checks, all through the same code paths as the app:

| Command | Prints |
|---|---|
| `SmartRoom --scan [--preset day] [--dim 40]` | The lights found, optionally after applying a preset or a brightness. |
| `SmartRoom --sun` | Today's sunrise and sunset as the app works them out. |
| `SmartRoom --cover picture.jpg` | The four lamp colours the Spotify scene would take from that picture. |

The package builds with the Command Line Tools alone. That toolchain has no SwiftUI macro plug-ins, so views keep their state in `ObservableObject`s instead of view-local `@State`.

For exact sun times set the coordinates (degrees, north and east positive):

```sh
defaults write local.smartroom.app sunLatitude -float 52.52
defaults write local.smartroom.app sunLongitude -float 13.40
```

## Limitations

- **Tested on one room.** One WiZ colour bulb (module `ESP25_SHRGB_01`) and one Yeelight Lightstrip 1S (model `strip6`, firmware 20), on macOS 27.2 with Swift 6.4. Other WiZ and Yeelight colour lamps speak the same protocols and should work; none were tried. More than two lights at once was never tried either.
- **A studio light never answers.** Its card shows what the app or the remote last asked for; a change made with the buttons on the lamp itself, or a press the Mac didn't hear, is not seen. One lamp was tried: a Yongeer SL-300Pro with its own remote. Other lamps of the same remote family probably differ in device type and commands.
- **A studio light's scenes move in small steps.** The lamp jumps to each level it is sent, and macOS puts a packet on air about every 180 ms, so a slow scene is a staircase of one-level steps; at low brightness a careful eye can see them.
- **The studio remote's warmth buttons may be mirrored the wrong way round.** Which of its two step codes is warmer was not checked; brightness steps, on, off and the direct warm/cold buttons were.
- **Only the studio remote's newer packet form is sent.** Its remote sends each press in two forms; the older one (manufacturer data) can't be advertised by a Mac, and as a list of UUIDs the lamp ignored it.
- **No automated tests.** Everything was checked by running it against the lamps and reading the packet trace.
- **The beat grid was checked in the logs, not on the lamps.** On the tracks it was run against, most detected kicks fell within one 10 ms hop of the grid. How long a lamp takes to show a command was not measured; that is what the timing slider is for.
- **A Yeelight strip hits every beat only in its music mode.** On its usual connection it refuses more than 60 commands a minute, so in Atmosphere, Wave and Pulse its part is one move per bar or two. Club asks it into its music mode (`set_music`): the strip connects back to the Mac and takes commands there without a limit (about 1100 in a few minutes of Club, none refused). That connection comes in to the Mac, so macOS may ask whether Smart Room may accept incoming connections; if it is refused, the strip plays Club the slow way. Letting it play a long sequence by itself (`start_cf` with 24 steps of 60 ms) made the strip's control port drop every connection until its power was pulled; the app uses `start_cf` only for a two-step blink.
- **Snares and drops are guesses from loudness**, checked on a synthetic drum track and by ear on a handful of songs. A track with something sharp on every beat gets few white accents; a loud start after a pause counts as a drop.
- **Club flashes.** Its Strong strength is hard flashing light on every kick. Do not use it around anyone sensitive to flashing light.
- **The beat is whatever the Mac is playing**, not Spotify alone: a notification sound or a video moves the lights too.
- **Spotify desktop app only.** The web player cannot be asked what is playing.
- **Sun times are approximate by default.** Without coordinates the app uses the reference city of the time zone, which can move sunrise and sunset by about twenty minutes.
- **Brightness is not balanced between hues.** A deep blue looks dimmer than an amber at the same setting.

Not affiliated with Spotify, WiZ, Signify, Yeelight or Yongeer.

## License

MIT, see `LICENSE`.
