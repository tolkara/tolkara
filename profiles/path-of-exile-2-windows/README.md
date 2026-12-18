# Path of Exile 2 for Windows

**Experimental.** The standalone Windows client reached Clearfell Encampment
on an iPad Pro M5 on 14 December 2026. Direct3D 11 through DXVK 1.10.3 ran
at about 29 fps at 1210×834, with stalls of up to 1.6 seconds as new graphics
pipelines appeared. These results predate the [Wine and FEX update](../../docs/WINDOWS.md).
For the native arm64 client see the [Mac profile](../path-of-exile-2).

## What worked

The patcher downloaded about 144 GB on the iPad. Sign-in, the e-mail unlock
step, saved sign-in and character selection worked. Choose a gateway manually
with the arrow beside the gateway field. Pings showed `?`, so automatic
selection could choose a distant server.

The profile enables `WINESHAREDDATAREADS=1` for reads of the Windows shared
data page and `DXVK_ASYNC=1` for asynchronous shader compilation. Without
the latter the game's watchdog stopped the process during area loading.
The game's own Vulkan renderer also drew town with a patched MoltenVK.
That experiment required additional runtime changes.

## Limits

The single-process Wine configuration cannot restart the patched client.
When the updater reported error `-2`, replacing `PathOfExile.exe` with the
updater's completed `PathOfExile.tmp` while the game was stopped allowed
the next launch to continue. Game controllers are unavailable.

Read the [online game and account risks](../path-of-exile-2#online-game-and-account-risk)
before signing in. See [Compatibility](../../COMPATIBILITY.md) for device results.
