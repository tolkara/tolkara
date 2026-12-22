#include "DebuggerArena.h"
#include "HostDiagnostics.h"
#include <TargetConditionals.h>
#include <errno.h>
#include <stdint.h>
#include <libkern/OSCacheControl.h>
#include <setjmp.h>
#include <signal.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

// The trap means something only on a device.
#if defined(__aarch64__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#define DA_PROTOCOL 1
#else
#define DA_PROTOCOL 0
#endif

static bool (*attachment)(void);
void da_attachment_probe(bool (*probe)(void)) { attachment = probe; }

// Attached now, not merely prepared: that flag survives the detach.
bool da_debugger_present(void) { return attachment ? attachment() : hd_debugger_attached(); }

bool da_plausible_region(const void *address) {
    uintptr_t value = (uintptr_t)address;
    if (!value || value == (uintptr_t)-1) return false;
    // Leftovers of an unserviced breakpoint rather than an address.
    if (value == 0x690000e0ull || value == 0xcccccccc690000e0ull) return false;
    return (value & ((uintptr_t)getpagesize() - 1)) == 0;
}

#if DA_PROTOCOL
// x16 selects the command; naked, the protocol names registers.
__attribute__((noinline, optnone, naked))
static void *jit26_prepare_region(void *address __attribute__((unused)),
                                  size_t length __attribute__((unused))) {
    __asm__ volatile("mov x16, #1\n"
                     "brk #0xf00d\n"
                     "ret\n");
}
__attribute__((noinline, optnone, naked))
static void jit26_detach(void) {
    __asm__ volatile("mov x16, #0\n"
                     "brk #0xf00d\n"
                     "ret\n");
}
#endif

#if DA_PROTOCOL
// Our own mapping, prepared where it is. An enabler that allocates chooses the
// address itself, and the iPad puts such memory far up the address space
// (0x7000000000 on an iPad Pro, iPadOS 27.2): beyond what an enabler script
// that writes addresses with 9 hexadecimal digits can name, so it prepares
// other pages and the arena never becomes executable. Below 64 GB every
// enabler can name the pages.
#define DA_CEILING ((uintptr_t)1 << 36)
static NCPreparation prepare_in_place(void *address, size_t size, void *context) {
    FILE *log = context;
    for (unsigned attempt = 0; attempt < 3; attempt++) {
        if (attempt) usleep(50 * 1000);   // the script can be busy for a moment
        if (log) { fprintf(log, "[debugger] asking for %zu bytes of our own mapping to be prepared, attempt %u\n", size, attempt + 1); fflush(log); }
        void *answer = jit26_prepare_region(address, size);
        if (answer == address) return NC_PREPARED;
        if (log) fprintf(log, "[debugger] attempt %u answered %s\n", attempt + 1,
                         da_plausible_region(answer) ? "another region" : "nothing usable");
    }
    return NC_REJECTED;
}
static NativeCodeMemory in_place_quarantine;
#endif

// Ask whatever is attached to let go.
static bool da_detached(FILE *log) {
    if (!da_debugger_present()) return true;
#if DA_PROTOCOL
    jit26_detach();
#else
    if (log) fprintf(log, "[debugger] nothing here can ask a debugger to let go\n");
#endif
    bool attached = da_debugger_present();
    if (log) fprintf(log, "[debugger] asked to let go; %s attached\n", attached ? "still" : "no longer");
    return !attached;
}

bool da_request_arena(NativeCodeMemory *memory, size_t size, FILE *log) {
#if !DA_PROTOCOL
    (void)memory; (void)size;
    if (log) fprintf(log, "[debugger] the breakpoint protocol exists only on an arm64 device\n");
    return false;
#else
    if (!da_debugger_present()) {
        if (log) fprintf(log, "[debugger] nothing has prepared this process; not trapping\n");
        return false;
    }
    if (nc_create_managed_below(memory, size, DA_CEILING, prepare_in_place, log, &in_place_quarantine)) {
        // An enabler marks each page it prepares with one byte; the arena starts zeroed.
        size_t page = (size_t)getpagesize();
        for (size_t offset = 0; offset < size; offset += page) ((volatile uint8_t *)memory->writable)[offset] = 0;
        if (log) fprintf(log, "[debugger] arena prepared in place rx=%p rw=%p size=%zu protection=%#x\n",
                         memory->executable, memory->writable, memory->size, hd_protection(memory->executable));
        return true;
    }
    if (in_place_quarantine.size) {
        if (log) fprintf(log, "[debugger] preparing our own mapping ended uncertain; not asking again\n");
        return false;
    }
    if (log) fprintf(log, "[debugger] our own mapping below 64 GB was not prepared (errno=%d); asking the enabler to allocate\n", errno);
    void *executable = NULL;
    for (unsigned attempt = 0; attempt < 3 && !executable; attempt++) {
        if (attempt) usleep(50 * 1000);   // the script can be busy for a moment
        if (log) { fprintf(log, "[debugger] requesting %zu bytes, attempt %u\n", size, attempt + 1); fflush(log); }
        // Null selects the debugger's own allocation; ours stays unexecutable.
        void *candidate = jit26_prepare_region(NULL, size);
        if (da_plausible_region(candidate)) executable = candidate;
        else if (log) fprintf(log, "[debugger] attempt %u answered %p\n", attempt + 1, candidate);
    }
    if (!executable) {
        if (log) fprintf(log, "[debugger] no executable region was provided\n");
        return false;
    }
    // What comes back is execute-only; the writable view is ours.
    if (!da_adopt_region(memory, executable, size, log)) return false;
    if (log) fprintf(log, "[debugger] arena rx=%p rw=%p size=%zu protection=%#x\n",
                     memory->executable, memory->writable, memory->size,
                     hd_protection(memory->executable));
    return true;
#endif
}

bool da_adopt_region(NativeCodeMemory *memory, void *region, size_t size, FILE *log) {
    if (nc_adopt(memory, region, size)) return true;
    int refusal = errno;
    size_t page = (size_t)getpagesize();
    // Give back exactly what was asked for, or nothing.
    bool released = region && !((uintptr_t)region % page) && size && !(size % page) &&
                    size <= NC_MAX_ARENA && !munmap(region, size);
    if (log) fprintf(log, "[debugger] region %p of %zu bytes refused errno=%d, %s\n",
                     region, size, refusal, released ? "given back" : "not given back");
    return false;
}

bool da_release_debugger(const NativeCodeMemory *memory, FILE *log) {
    if (!memory || !memory->executable) return false;
    (void)da_detached(log);
    // Whether execute survives the detach is the device's answer.
    bool executable = hd_is_executable(memory->executable);
    if (log) fprintf(log, "[debugger] the arena %s executable (protection %#x)\n",
                     executable ? "is still" : "is no longer", hd_protection(memory->executable));
    return executable;
}

// The protection flags say what was asked for, not what the system will run:
// pages an enabler did not really prepare are still reported executable, and
// entering them ends the app. Run one instruction of our own in the arena's
// first page instead, with the fault caught. Nothing else runs yet.
#if defined(__aarch64__)
// On a device every entry is checked; elsewhere only a test asks for it.
static bool execution_checked = DA_PROTOCOL;
void da_execution_check(bool checked) { execution_checked = checked; }
static sigjmp_buf execute_probe;
static void execute_fault(int number) { (void)number; siglongjmp(execute_probe, 1); }
static bool da_executes(const NativeCodeMemory *memory) {
    if (!memory->writable || memory->size < 4) return false;
    uint32_t saved, ret = 0xd65f03c0;
    memcpy(&saved, memory->writable, 4);
    memcpy(memory->writable, &ret, 4);
    sys_icache_invalidate(memory->executable, 4);
    struct sigaction catch = {0}, bus, segv;
    catch.sa_handler = execute_fault; sigemptyset(&catch.sa_mask);
    sigaction(SIGBUS, &catch, &bus); sigaction(SIGSEGV, &catch, &segv);
    volatile bool ran = false;
    if (!sigsetjmp(execute_probe, 1)) { ((void (*)(void))memory->executable)(); ran = true; }
    sigaction(SIGBUS, &bus, NULL); sigaction(SIGSEGV, &segv, NULL);
    memcpy(memory->writable, &saved, 4);
    sys_icache_invalidate(memory->executable, 4);
    return ran;
}
#else
void da_execution_check(bool checked) { (void)checked; }
#endif

// Every route into guest code passes here.
bool da_entry_allowed(const NativeCodeMemory *memory, FILE *log) {
    if (!memory || !memory->executable) return false;
    if (!da_detached(log)) {
        if (log) fprintf(log, "[debugger] something is still attached to this process\n");
        return false;
    }
    if (!hd_is_executable(memory->executable)) {
        if (log) fprintf(log, "[debugger] the arena is not executable: nothing prepared it,"
                              " or it did not survive detaching\n");
        return false;
    }
#if defined(__aarch64__)
    if (execution_checked && !da_executes(memory)) {
        if (log) fprintf(log, "[debugger] the arena is marked executable but the system does not run it:"
                              " the enabler did not prepare these pages\n");
        return false;
    }
#endif
    return true;
}
