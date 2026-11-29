#pragma once
#include <stdbool.h>

// A floating movement stick from direct finger input: its centre is where the
// finger lands and follows the finger past the rim. Coordinates are UIKit
// points (y down). It reports direction keys only; it never generates input
// on its own or inspects a guest.
enum { AKStickUp = 1, AKStickLeft = 2, AKStickDown = 4, AKStickRight = 8 };
typedef void (*AKStickEmit)(void *context, unsigned direction, bool pressed);
typedef struct {
    bool active;
    double originX, originY, x, y;
    unsigned directions;
} AKStick;

#define AKStickDeadZone 12.0
#define AKStickRadius 56.0

void AKStickBegin(AKStick *stick, double x, double y);
void AKStickMove(AKStick *stick, double x, double y, AKStickEmit emit, void *context);
// Lifting or cancelling releases every direction still pressed.
void AKStickEnd(AKStick *stick, AKStickEmit emit, void *context);
// The directions pressed for an offset from the centre: one or, on a diagonal, two.
unsigned AKStickDirections(double dx, double dy);

// Run lock: forward (AKStickUp) held without a finger until it is turned
// off, for running while the other hand turns the camera or uses the
// pointer. The stick still steers: its own forward adds nothing while the
// lock holds it and its release leaves it held; sideways keys pass through
// (running while strafing); pulling back (AKStickDown) turns the lock off, as
// a game's own autorun stops. Every stick key change goes through
// AKRunLockStick, which forwards it merged with the lock; a key is never
// pressed twice or released while still wanted.
typedef struct {
    bool locked;
    unsigned stick;     // the stick's directions held now
    bool forward;       // forward is down
} AKRunLock;
void AKRunLockSet(AKRunLock *lock, bool locked, AKStickEmit emit, void *context);
void AKRunLockStick(AKRunLock *lock, unsigned direction, bool pressed, AKStickEmit emit, void *context);
