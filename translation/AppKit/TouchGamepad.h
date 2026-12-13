#pragma once
#include <stdbool.h>

// The on-screen gamepad (TOLKARA_TOUCH_MODE=gamepad): a controller's buttons
// for a game that reads a keyboard and mouse. Each button holds a key, a mouse
// button or a modifier while touched; the left half of the game is the left
// stick (W, A, S and D, TouchStick.h) and the right half the right stick, which
// aims: it puts the pointer on a circle around the middle of the game, where
// such a game draws the character. It never generates input on its own and
// never inspects a guest.
enum {
    AKPadL2, AKPadL1, AKPadL3, AKPadUp, AKPadLeft, AKPadRight, AKPadDown,
    AKPadOptions, AKPadR2, AKPadR1, AKPadR3, AKPadTriangle, AKPadSquare, AKPadCircle, AKPadCross,
    AKPadButtonCount
};
typedef enum { AKPadNothing, AKPadKey, AKPadMouse, AKPadModifier } AKPadKind;
typedef struct {
    AKPadKind kind;
    // A key: its macOS virtual key code and character. A mouse button: 0 left,
    // 1 right, 2 middle. A modifier: its keyboard usage (0xE0 Control, 0xE1
    // Shift, 0xE2 Option).
    unsigned short code;
    char character;
} AKPadBinding;

// The bindings a profile names in TOLKARA_TOUCH_GAMEPAD, over the defaults:
// "button=input" pairs separated by commas, e.g. "l2=ctrl,cross=lmb,up=1".
// Buttons: l1 l2 l3 r1 r2 r3 up down left right options triangle square circle
// cross. Inputs: a letter or digit, space, esc, tab, return, shift, ctrl, alt,
// lmb, rmb, mmb, or none. A pair it cannot read is skipped. Returns how many
// pairs were applied.
unsigned AKPadBindings(const char *spec, AKPadBinding bindings[AKPadButtonCount]);

// The right stick's pointer for an offset from where the finger landed, in a
// game of this size: on a circle around the middle whose radius grows with the
// offset up to `AKPadAimReach` of the shorter side. False inside the dead zone
// (the pointer stays where it is).
#define AKPadAimReach 0.36
bool AKPadAim(double dx, double dy, double width, double height, double *x, double *y);
