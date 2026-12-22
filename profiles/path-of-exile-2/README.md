# Path of Exile 2

**Experimental.** On an iPad Pro M5 you can sign in, select a character and
play. Standing at the Clearfell waypoint at low settings averaged 33.6 fps
at 2420×1668 with MetalFX Performance on client 334416 in December 2026.
During the 60-second sample, 81% of presentation intervals exceeded 17.17 ms.
The longest was 66.7 ms. Combat is unmeasured at these settings.

The test used Adaptive VSync, triple buffering, a 60 fps foreground cap,
dynamic particle culling, no dynamic resolution and no screen-space effects.
Audio output was muted for this run. The iPad reported fair thermal pressure.
A separate run with the experimental MetalKit timer averaged 32.8 fps
over 55 seconds. Leave the default display link enabled.

Ogham Farmlands took
197 seconds to load on the first visit and 44 seconds on the next. The Mac
client sometimes quits in town with `Network::DeserialisationFailure`.
This also happened when running directly on macOS.

On iPhone Duo, sign-in works but iOS can end the game while loading town.
Even at reduced settings the town needed about 7.7 GB on the iPad, above
the phone's 6656 MB per-app limit. See [Compatibility](../../COMPATIBILITY.md).

Path of Exile 2 has a macOS arm64 client (version 1.0, December 2026). The same
application is in the Steam install (`PathOfExileClient.app`) and in the
standalone client's install (`Path of Exile 2.app`); the executables are
identical. Nothing from the game is included here.

## Steam or standalone

Started by Steam, the game signs in through the Steam client that is running
beside it. There is no Steam client on the iPad, and with Steam's `SteamAppId`
set the game quits when it does not find one. Started without it, the same
application is Grinding Gear Games' standalone client: it patches itself and
its data from the publisher's servers and you sign in with your Path of Exile
account. That is how this profile runs it.

If your account was made through Steam, give it an e-mail address and a
password on pathofexile.com first; the same characters are then there in the
standalone client.

## Setting up

Build and install Tolkara with the `libcurl.4` adapter (the game does all its
HTTP through libcurl, which iPadOS does not have):

```bash
tools/build_curl.sh
```

and in `local.env`:

```
TOLKARA_EXPERIMENTAL_ADAPTERS=libcurl.4
```

Then install Tolkara ([docs/BUILDING.md](../../docs/BUILDING.md)) and copy the
application bundle, about 130 MB:

```bash
python3 profiles/path-of-exile-2/install.py
```

It takes Steam's copy, or the standalone client's, or the bundle you name with
`--source`. On the iPad it becomes
`Documents/Path of Exile 2/Path of Exile 2.app`.

Start **Path of Exile 2** in Tolkara. The game's updater window opens and
downloads the game data, about 150 GB, into
`Documents/Path of Exile 2/Content.ggpk`. Keep Tolkara in front while it does:
iPadOS stops an app in the background. An interrupted download goes on at the
next start. Then **Launch**; once the data is complete, later starts go
straight to the game. Space or Escape skips the opening cinematic. Escape on
the login screen quits the game.

## What the profile and the runtime do

- The game keeps its data, and expects its own application, in
  `~/Library/Application Support/Path of Exile 2`. The profile's `homeLinks`
  makes that folder a link to `Documents/Path of Exile 2`, so the client finds
  itself at the place it would have installed itself to and the data is yours
  to see in the Files app.
- At each start the client hashes its own executable and compares it with the
  one the patch server names. When they match it goes on; when Grinding Gear
  Games has released a new client they do not, and the game downloads the
  new application as `update.dat` and has `/usr/bin/ditto` unpack it over
  itself. An iPad app cannot start programs, so Tolkara unpacks the archive
  itself when the game asks for that (the result is held against ditto's in
  `tests/test_task_unpack.m`).
  This has not yet met a real update on the iPad. If the game still shows
  "Path of Exile has encountered an unknown problem", copy the updated
  application from your Mac again (`install.py`) after the game has updated
  there.
- The game defines the C++ `operator new` and `delete`; the loader makes the
  system's libraries use them, as dyld does on macOS.
- The updater's window and the game's view come from storyboards; its
  controls are AppKit controls drawn by UIKit ones.

**Execution mode.** Developer service. The application and its libraries need
about 148 MB of prepared memory, 43 s per launch on an iPad Pro M5.

## Touch controls

On an iPhone, or an iPad with On-Screen Controls switched on, the columns
beside the game hold the game's keys and mouse buttons, each button labelled
with what it sends (keys mode, `docs/TOUCH_INPUT.md`). The macOS client has no
controller input, with or without Steam, so the game keeps its keyboard and
mouse interface. Choose WASD movement in the game.

| Left column, from the top | The game's default use | Right column, from the top | The game's default use |
| --- | --- | --- | --- |
| Keyboard | | Esc | Menu, closes panels |
| Pointer or sticks | | Q | Skill 4 |
| Ctrl (held) | Second set: with Q, E, R, T or F it is skill 9 to 13 | E | Skill 5 |
| T | Skill 7 | R | Skill 6 |
| F | Skill 8 | MMB | Skill 2 |
| 1 | Flask 1 (life) | RMB | Skill 3 |
| 2 | Flask 2 (mana) | Space | Dodge roll |
| I | Inventory | LMB | Skill 1, and interact or pick up |
| Tab | Map | | |

The left half of the game is a stick for W, A, S and D; the right half is a
stick that puts the pointer around the character, to aim.

The keys are the game's defaults for WASD movement, read from the settings
file the game writes (`Preferences/poe2_production_Config.ini`,
`[WASD_ACTION_KEYS]`).

What a key does is the game's own binding (Options, Input). To change one, edit `TOLKARA_TOUCH_GAMEPAD` in `profile.json` or rebind the key
in the game. The controller button in the left column switches to a pointer
for menus; there, a double tap and slide drags with the left button. Tested only on our own test screen in the iPhone Duo simulator,
not yet in the game.

## Online game and account risk

Path of Exile 2 is an online game, and Grinding Gear Games does not support
Tolkara. Playing on a system the game was not released for may be against its
terms of use. Tolkara does not change the game, but your account could still be
suspended or banned. That risk is yours alone; read "Online games and account
risk" in the [README](../../README.md).

What is known about the publisher and compatibility layers:

- December 2024: at its early access launch the Windows game ran on Steam Deck
  and Linux through Proton
  ([GamingOnLinux](https://www.gamingonlinux.com/2024/12/path-of-exile-2-now-in-early-access-and-it-works-on-steam-deck-linux/)).
- March 2025: players on Linux and Steam Deck were shown a warning about
  cheating software. Hotfix 0.1.1f followed with the note "Fixed Steam Deck and
  other Wine-based clients being incorrectly warned for modifying the client"
  ([GamingOnLinux](https://www.gamingonlinux.com/2025/03/path-of-exile-2-gets-a-fix-for-linux-steam-deck-being-detected-as-cheating)).
- May 2026: the game's director said the team had added interface scaling so
  that the game could have defaults for the Steam Deck
  ([GamingOnLinux](https://gamingonlinux.com/2026/05/path-of-exile-2-should-hopefully-be-steam-deck-verified-with-the-next-major-update)).

None of this covers an iPad running the Mac client.
