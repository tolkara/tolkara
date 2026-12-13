#include "TouchGamepad.h"
#include "TouchStick.h"
#include <math.h>
#include <string.h>

static const char *const names[AKPadButtonCount] = {
    "l2", "l1", "l3", "up", "left", "right", "down",
    "options", "r2", "r1", "r3", "triangle", "square", "circle", "cross"};
// A common action game's keys: skills on the mouse buttons and Q, E, R, T,
// Space to dodge, 1 and 2 for flasks, Control for the second set of skills.
static const char *const defaults =
    "l2=ctrl,l1=t,l3=f,up=1,left=3,right=2,down=tab,"
    "options=esc,r2=r,r1=rmb,r3=mmb,triangle=e,square=q,circle=space,cross=lmb";

// macOS virtual key codes of a US keyboard's letters and digits.
static const unsigned short letters[26] = {0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6};
static const unsigned short digits[10] = {29,18,19,20,21,23,22,26,28,25};

static bool same(const char *text, size_t length, const char *word) {
    return strlen(word) == length && !strncmp(text, word, length);
}
static bool input(const char *text, size_t length, AKPadBinding *binding) {
    AKPadBinding b = {AKPadKey, 0, 0};
    if (length == 1 && text[0] >= 'a' && text[0] <= 'z') { b.code = letters[text[0] - 'a']; b.character = text[0]; }
    else if (length == 1 && text[0] >= '0' && text[0] <= '9') { b.code = digits[text[0] - '0']; b.character = text[0]; }
    else if (same(text, length, "space")) { b.code = 49; b.character = ' '; }
    else if (same(text, length, "esc")) { b.code = 53; b.character = 0x1b; }
    else if (same(text, length, "tab")) { b.code = 48; b.character = '\t'; }
    else if (same(text, length, "return")) { b.code = 36; b.character = '\r'; }
    else if (same(text, length, "ctrl")) { b.kind = AKPadModifier; b.code = 0xE0; }
    else if (same(text, length, "shift")) { b.kind = AKPadModifier; b.code = 0xE1; }
    else if (same(text, length, "alt")) { b.kind = AKPadModifier; b.code = 0xE2; }
    else if (same(text, length, "lmb")) { b.kind = AKPadMouse; b.code = 0; }
    else if (same(text, length, "rmb")) { b.kind = AKPadMouse; b.code = 1; }
    else if (same(text, length, "mmb")) { b.kind = AKPadMouse; b.code = 2; }
    else if (same(text, length, "none")) b.kind = AKPadNothing;
    else return false;
    *binding = b;
    return true;
}
static unsigned apply(const char *spec, AKPadBinding bindings[AKPadButtonCount]) {
    unsigned applied = 0;
    while (spec && *spec) {
        const char *end = strchr(spec, ','), *equals;
        size_t length = end ? (size_t)(end - spec) : strlen(spec);
        equals = memchr(spec, '=', length);
        if (equals)
            for (unsigned button = 0; button < AKPadButtonCount; button++)
                if (same(spec, (size_t)(equals - spec), names[button]) &&
                    input(equals + 1, length - (size_t)(equals + 1 - spec), &bindings[button])) { applied++; break; }
        spec = end ? end + 1 : 0;
    }
    return applied;
}
unsigned AKPadBindings(const char *spec, AKPadBinding bindings[AKPadButtonCount]) {
    memset(bindings, 0, sizeof(AKPadBinding) * AKPadButtonCount);
    apply(defaults, bindings);
    return apply(spec, bindings);
}

bool AKPadAim(double dx, double dy, double width, double height, double *x, double *y) {
    double distance = hypot(dx, dy);
    if (!(distance >= AKStickDeadZone) || !(width > 0) || !(height > 0)) return false;
    double reach = AKPadAimReach * fmin(width, height) * fmin(1, distance / AKStickRadius);
    *x = width / 2 + dx / distance * reach;
    *y = height / 2 + dy / distance * reach;
    return true;
}
