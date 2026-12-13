# Path of Exile 2

**Status: experimental.** On an iPad Pro M5 the game's own updater runs, finds
the client current and downloads the game data; the client then plays its
opening cinematic with sound and shows the login screen and the Options
panel, with keyboard and pointer. Signing in and playing have not been tried.
See [COMPATIBILITY.md](../../COMPATIBILITY.md).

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
  new application and tries to start it to replace itself. An iPad app cannot
  start programs, so that step fails with the game's message "Path of Exile
  has encountered an unknown problem". Copy the updated application from your
  Mac again (`install.py`) after the game has updated there.
- The game defines the C++ `operator new` and `delete`; the loader makes the
  system's libraries use them, as dyld does on macOS.
- The updater's window and the game's view come from storyboards; its
  controls are AppKit controls drawn by UIKit ones.

**Execution mode.** Developer service. The application and its libraries need
about 148 MB of prepared memory, 43 s per launch on an iPad Pro M5.

## Touch controls

On an iPhone, or an iPad with On-Screen Controls switched on, the columns
beside the game are a controller's buttons (gamepad mode, `docs/TOUCH_INPUT.md`).
The macOS client reads controllers only through Steam, which is not on the
device, so each button sends a key or a mouse button and the game keeps its
keyboard and mouse interface. Choose WASD movement in the game.

| Button | Sends | What the game does with it by default |
| --- | --- | --- |
| Left stick (left half) | W A S D | Move |
| Right stick (right half) | Pointer around the character | Aim |
| Cross | Left mouse button | Skill 1, and interact or pick up |
| Circle | Space | Dodge roll |
| Square | Q | Skill 4 |
| Triangle | E | Skill 5 |
| R1 | Right mouse button | Skill 3 |
| R2 | R | Skill 6 |
| R3 | Middle mouse button | Skill 2 |
| L1 | T | Skill 7 |
| L2 | Control (held) | Second set: with Square, Triangle, R2, L1 or L3 it is skill 9 to 13 |
| L3 | F | Skill 8 |
| Left | 1 | Flask 1 (life) |
| Right | 2 | Flask 2 (mana) |
| Down | Tab | Map |
| Up | I | Inventory |
| Options | Escape | Menu, and closes panels |

The keys are the game's defaults for WASD movement, read from the settings
file the game writes (`Preferences/poe2_production_Config.ini`,
`[WASD_ACTION_KEYS]`). The buttons follow what guides give for the game's
controller layout on other systems where they agree: Cross interacts, Circle
rolls, L2 holds the second set of skills, Left and Right are the flasks and
Down is the map. The guides disagree about the rest, and Options is Escape
here, not the inventory, because nothing else closes a panel.

What a key does is the game's own binding (Options, Input). To change one, edit `TOLKARA_TOUCH_GAMEPAD` in `profile.json` or rebind the key
in the game. The controller button in the left column switches to a pointer
for menus. Tested only on our own test screen in the iPhone Duo simulator,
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
