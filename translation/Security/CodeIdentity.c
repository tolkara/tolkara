// The application's own code-signing identity.
//
// SecCodeCopySelf names the running program. Under Tolkara that is the host
// app, whose signature says nothing about the application: one that checks a
// downloaded update against "the requirement this app was signed with" (Path
// of Exile 2's updater does, with SecStaticCodeCheckValidity) must get the
// application's own signature, as it is on disk in the bundle the user copied.
// So the answer is the static code of the application's bundle. Every check
// made with it is the system's own; nothing is accepted here.
#include "AKSupport.h"
#include <CoreFoundation/CoreFoundation.h>
#include <string.h>

typedef int32_t OSStatus;
OSStatus SecStaticCodeCreateWithPath(CFURLRef path, uint32_t flags, CFTypeRef *staticCode);

OSStatus SecCodeCopySelf(uint32_t flags, CFTypeRef *self) {
    (void)flags;
    if (!self) return -50;   // errSecParam
    *self = NULL;
    const char *bundle = AKGuestBundlePath();
    if (!bundle) return -67065;   // errSecCSNoSuchCode
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, (const UInt8 *)bundle, (CFIndex)strlen(bundle), true);
    if (!url) return -67065;
    OSStatus status = SecStaticCodeCreateWithPath(url, 0, self);
    CFRelease(url);
    AKLogC("[Security] SecCodeCopySelf: the application's bundle signature, status %d", (int)status);
    return status;
}

// The application's own entitlements. SecTaskCopyValueForEntitlement on the
// running task answers for the host app, an iOS app with entitlements of its
// own; an application asking whether it is sandboxed (Path of Exile 2 asks for
// com.apple.security.app-sandbox) would be told about Tolkara. The answer is
// the application's: it is not started with its own entitlements here, so it
// has none, as a Mac application distributed outside the App Store has no
// sandbox entitlement.
CFTypeRef SecTaskCopyValueForEntitlement(CFTypeRef task, CFStringRef entitlement, CFErrorRef *error) {
    (void)task;
    if (error) *error = NULL;
    char name[128] = "";
    if (entitlement) CFStringGetCString(entitlement, name, sizeof name, kCFStringEncodingUTF8);
    AKLogC("[Security] SecTaskCopyValueForEntitlement %s: the application has no entitlements here", name);
    return NULL;
}
