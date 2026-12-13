#include "TouchGamepad.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

int main(void) {
    AKPadBinding b[AKPadButtonCount];
    assert(AKPadBindings(0, b) == 0);
    assert(b[AKPadCross].kind == AKPadMouse && b[AKPadCross].code == 0);
    assert(b[AKPadR1].kind == AKPadMouse && b[AKPadR1].code == 1);
    assert(b[AKPadL2].kind == AKPadModifier && b[AKPadL2].code == 0xE0);
    assert(b[AKPadCircle].kind == AKPadKey && b[AKPadCircle].code == 49 && b[AKPadCircle].character == ' ');
    assert(b[AKPadSquare].kind == AKPadKey && b[AKPadSquare].code == 12 && b[AKPadSquare].character == 'q');
    assert(b[AKPadUp].code == 18 && b[AKPadUp].character == '1');
    for (unsigned i = 0; i < AKPadButtonCount; i++) assert(b[i].kind != AKPadNothing);
    // A profile's pairs replace defaults; what it cannot read is skipped.
    assert(AKPadBindings("cross=rmb,l3=none,up=0,bogus=q,r2=f13,l1,=,triangle=shift", b) == 4);
    assert(b[AKPadCross].kind == AKPadMouse && b[AKPadCross].code == 1);
    assert(b[AKPadL3].kind == AKPadNothing);
    assert(b[AKPadUp].code == 29 && b[AKPadUp].character == '0');
    assert(b[AKPadR2].kind == AKPadKey && b[AKPadR2].character == 'r');
    assert(b[AKPadL1].character == 't');
    assert(b[AKPadTriangle].kind == AKPadModifier && b[AKPadTriangle].code == 0xE1);

    double x = -1, y = -1;
    assert(!AKPadAim(3, 4, 800, 400, &x, &y) && x == -1);       // dead zone
    assert(!AKPadAim(100, 0, 0, 400, &x, &y));
    assert(AKPadAim(200, 0, 800, 400, &x, &y));                 // past the rim: full reach, to the right
    assert(fabs(x - (400 + 0.36 * 400)) < 1e-9 && fabs(y - 200) < 1e-9);
    assert(AKPadAim(0, -28, 800, 400, &x, &y));                 // half way: half the reach, up
    assert(fabs(x - 400) < 1e-9 && fabs(y - (200 - 0.18 * 400)) < 1e-9);
    assert(AKPadAim(-30, 40, 400, 900, &x, &y));                // a diagonal keeps its direction
    assert(fabs((x - 200) / (y - 450) - (-30.0 / 40)) < 1e-9);
    puts("touch gamepad bindings and aim: PASS");
}
