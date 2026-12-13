// An application's own operator new and delete, for the system's libraries too.
//
// A macOS program may define the global C++ allocation functions. dyld then
// makes every library use them, the system's libc++ included (it rewrites the
// shared cache's uses of those weak symbols), and programs rely on it: a
// std::string that libc++ grew is released by the program's inlined destructor
// with the program's operator delete. Tolkara's loader binds the application
// and the libraries it carries to those definitions; the system's libraries
// are not its to bind, and the host app's dyld knows nothing of the guest.
//
// So when the loader finds such definitions it does dyld's part here: every
// pointer slot of a loaded system image that holds libc++abi's operator new or
// delete is pointed at a forwarder in this file instead, for the images loaded
// now and those loaded later. The slots are the ones dyld itself would rewrite
// (calls to these replaceable functions always go through a pointer).
//
// Memory the system allocated before that moment must not reach the
// application's operator delete, which expects its own block layout. Such a
// pointer is the start of a malloc block, and it is returned to malloc. What
// the application's operator new returns is taken to be inside a block of its
// own (a header before the object), as it is for the programs seen so far; a
// program whose operator new returned bare malloc blocks would have them
// freed directly, which is what its operator delete would have done. One case
// is not told apart: an empty object the application itself allocated (not
// through these forwarders) and a system library frees.
//
// The forwarders are also this image's own strong definitions of the five
// functions: where dyld applies an app's definitions to the shared cache by
// itself, the same code serves. This file is C++ for that reason (the linker
// then marks the image); it uses nothing from libc++.
#include "GuestOperatorNew.h"
#include <atomic>
#include <dlfcn.h>
#include <execinfo.h>
#include <stdio.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <new>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default"), used))

typedef void *(*NewFunction)(size_t);
typedef void *(*NothrowFunction)(size_t, const void *);
typedef void (*DeleteFunction)(void *);

static std::atomic<NewFunction> guest_new, guest_new_array;
static std::atomic<NothrowFunction> guest_new_nothrow;
static std::atomic<DeleteFunction> guest_delete, guest_delete_array;
static std::atomic<unsigned long> rebound_slots, rebound_images;

// libc++abi's functions and the forwarders that replace them, in one order.
enum { MAX_FUNCTIONS = 32 };
static uintptr_t system_function[MAX_FUNCTIONS], forwarder[MAX_FUNCTIONS];
static int function_count;

static void *host_new(size_t size, int may_fail) {
    void *result = malloc(size ? size : 1);
    if (!result && !may_fail) {
        static const char message[] = "[native] operator new: out of memory\n";
        (void)write(STDERR_FILENO, message, sizeof message - 1);
        abort();
    }
    return result;
}

// Diagnostic (TOLKARA_OPERATOR_NEW_TRACE=1): pointers handed to the
// application's operator delete that no malloc block starts 16 bytes before
// (the header of the one application seen so far), with the bytes before them
// and who freed them.
static void trace_delete(void *pointer) {
    static std::atomic<int> state, shown;
    int on = state.load();
    if (!on) { on = getenv("TOLKARA_OPERATOR_NEW_TRACE") ? 1 : 2; state = on; }
    if (on != 1 || malloc_size((void *)((uintptr_t)pointer - 16)) || shown.fetch_add(1) >= 40) return;
    unsigned long long before[2] = {0, 0};
    vm_size_t got = 0;
    vm_read_overwrite(mach_task_self(), (vm_address_t)pointer - 16, 16, (vm_address_t)before, &got);
    void *frames[8]; int count = backtrace(frames, 8);
    char line[640];
    int length = snprintf(line, sizeof line, "[operator-delete] %p before=%016llx %016llx", pointer, before[0], before[1]);
    for (int i = 2; i < count && length > 0 && length < (int)sizeof line - 96; i++) {
        Dl_info info = {};
        const char *image = dladdr(frames[i], &info) && info.dli_fname ? strrchr(info.dli_fname, '/') : nullptr;
        length += snprintf(line + length, sizeof line - (size_t)length, " < %s %.60s", image ? image + 1 : "?", info.dli_sname ? info.dli_sname : "?");
    }
    if (length > 0 && length < (int)sizeof line - 1) { line[length++] = '\n'; (void)write(STDERR_FILENO, line, (size_t)length); }
}

// True when the pointer was released here: the start of a malloc block is the
// system's own allocation, not the application's.
static inline int host_delete(void *pointer) {
    malloc_zone_t *zone = malloc_zone_from_ptr(pointer);
    if (!zone) { trace_delete(pointer); return 0; }
    malloc_zone_free(zone, pointer);
    return 1;
}

// A request for no bytes is forwarded as one for a byte. The application's
// header may be as large as malloc's smallest block; an empty object would
// then sit exactly where the next small block starts and be taken for the
// system's own when it is freed (a zero-length array in CoreAudio was).
static inline size_t forwarded(size_t size) { return size ? size : 1; }

EXPORT void *operator new(size_t size) {
    NewFunction function = guest_new.load(std::memory_order_acquire);
    return function ? function(forwarded(size)) : host_new(size, 0);
}

EXPORT void *operator new[](size_t size) {
    NewFunction function = guest_new_array.load(std::memory_order_acquire);
    return function ? function(forwarded(size)) : host_new(size, 0);
}

EXPORT void *operator new(size_t size, const std::nothrow_t &tag) noexcept {
    NothrowFunction nothrow = guest_new_nothrow.load(std::memory_order_acquire);
    if (nothrow) return nothrow(forwarded(size), &tag);
    NewFunction function = guest_new.load(std::memory_order_acquire);
    return function ? function(forwarded(size)) : host_new(size, 1);
}

EXPORT void operator delete(void *pointer) noexcept {
    if (!pointer) return;
    DeleteFunction function = guest_delete.load(std::memory_order_acquire);
    if (!function) { free(pointer); return; }
    if (!host_delete(pointer)) function(pointer);
}

EXPORT void operator delete[](void *pointer) noexcept {
    if (!pointer) return;
    DeleteFunction function = guest_delete_array.load(std::memory_order_acquire);
    if (!function) { free(pointer); return; }
    if (!host_delete(pointer)) function(pointer);
}

// The nothrow forms as libc++abi's behave when the plain ones are replaced:
// the application's own nothrow form where it has one, else its plain form.
static void *forward_new_nothrow(size_t size) { return operator new(size, std::nothrow); }
static void *forward_new_array_nothrow(size_t size) {
    NewFunction function = guest_new_array.load(std::memory_order_acquire);
    return function ? function(forwarded(size)) : host_new(size, 1);
}

// One pointer slot: a system function's address (pointer authentication bits,
// if any, removed for the comparison) becomes its forwarder's.
static bool rebind_slot(uintptr_t *slot) {
    uintptr_t value = *slot & 0x00007fffffffffffULL;
    for (int i = 0; i < function_count; i++) {
        if (value != system_function[i]) continue;
        vm_address_t page = (vm_address_t)slot & ~(vm_address_t)(vm_page_size - 1);
        // Shared cache data is mapped read-only and shared: take a private writable copy of the page.
        if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
            return false;
        *slot = forwarder[i];
        return true;
    }
    return false;
}

static void rebind_image(const struct mach_header *header, intptr_t slide) {
    if (!header || header->magic != MH_MAGIC_64) return;
    const struct load_command *command = (const struct load_command *)((const struct mach_header_64 *)header + 1);
    unsigned long count = 0;
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        if (strncmp(segment->segname, "__DATA", 6) && strncmp(segment->segname, "__AUTH", 6)) continue;
        const struct section_64 *section = (const struct section_64 *)(segment + 1);
        for (uint32_t j = 0; j < segment->nsects; j++, section++) {
            uint32_t type = section->flags & SECTION_TYPE;
            if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS &&
                strncmp(section->sectname, "__got", 16) && strncmp(section->sectname, "__auth_got", 16) &&
                strncmp(section->sectname, "__auth_ptr", 16)) continue;
            uintptr_t *slot = (uintptr_t *)(section->addr + slide);
            for (uint64_t k = 0; k < section->size / sizeof(uintptr_t); k++)
                if (rebind_slot(slot + k)) count++;
        }
    }
    if (count) { rebound_slots += count; rebound_images++; }
}

extern "C" void ng_operator_new_adopt(void *new_function, void *new_array, void *new_nothrow,
                                      void *delete_function, void *delete_array) {
    // Without both halves of a pair nothing is forwarded: mixing an
    // application's operator new with the host's free corrupts either heap.
    if (!new_function || !delete_function || guest_new.load()) return;
    guest_new_array = (NewFunction)(new_array ? new_array : new_function);
    guest_new_nothrow = (NothrowFunction)new_nothrow;
    guest_delete = (DeleteFunction)delete_function;
    guest_delete_array = (DeleteFunction)(delete_array ? delete_array : delete_function);
    guest_new = (NewFunction)new_function;
    // Every form without an alignment argument. On macOS the application's
    // five reach all of them: libc++abi's sized, nothrow and typed forms call
    // the plain ones when those are replaced. The aligned forms stay
    // libc++abi's own on both sides. A typed form's descriptor argument
    // follows the size or the pointer and is not needed by the plain one.
    void *(*plain_new)(size_t) = &operator new;
    void *(*array_new)(size_t) = &operator new[];
    void *(*nothrow_new)(size_t) = &forward_new_nothrow;
    void *(*nothrow_array)(size_t) = &forward_new_array_nothrow;
    void (*plain_delete)(void *) noexcept = &operator delete;
    void (*array_delete)(void *) noexcept = &operator delete[];
    const struct { const char *name; uintptr_t to; } table[] = {
        {"_Znwm", (uintptr_t)plain_new}, {"_ZnwmSt19__type_descriptor_t", (uintptr_t)plain_new},
        {"_Znam", (uintptr_t)array_new}, {"_ZnamSt19__type_descriptor_t", (uintptr_t)array_new},
        {"_ZnwmRKSt9nothrow_t", (uintptr_t)nothrow_new}, {"_ZnwmSt19__type_descriptor_tRKSt9nothrow_t", (uintptr_t)nothrow_new},
        {"_ZnamRKSt9nothrow_t", (uintptr_t)nothrow_array}, {"_ZnamSt19__type_descriptor_tRKSt9nothrow_t", (uintptr_t)nothrow_array},
        {"_ZdlPv", (uintptr_t)plain_delete}, {"_ZdlPvm", (uintptr_t)plain_delete}, {"_ZdlPvRKSt9nothrow_t", (uintptr_t)plain_delete},
        {"_ZdlPvSt19__type_descriptor_t", (uintptr_t)plain_delete}, {"_ZdlPvSt19__type_descriptor_tm", (uintptr_t)plain_delete},
        {"_ZdlPvSt19__type_descriptor_tRKSt9nothrow_t", (uintptr_t)plain_delete},
        {"_ZdaPv", (uintptr_t)array_delete}, {"_ZdaPvm", (uintptr_t)array_delete}, {"_ZdaPvRKSt9nothrow_t", (uintptr_t)array_delete},
        {"_ZdaPvSt19__type_descriptor_t", (uintptr_t)array_delete}, {"_ZdaPvSt19__type_descriptor_tm", (uintptr_t)array_delete},
        {"_ZdaPvSt19__type_descriptor_tRKSt9nothrow_t", (uintptr_t)array_delete},
    };
    void *library = dlopen("/usr/lib/libc++abi.dylib", RTLD_NOLOAD | RTLD_LAZY);
    if (!library) library = dlopen("/usr/lib/libc++abi.dylib", RTLD_LAZY);
    for (size_t i = 0; library && i < sizeof table / sizeof table[0] && function_count < MAX_FUNCTIONS; i++) {
        uintptr_t address = (uintptr_t)dlsym(library, table[i].name) & 0x00007fffffffffffULL;
        // Where dyld already applied this image's definitions, the lookup answers with them: nothing to rebind.
        if (!address || address == table[i].to) continue;
        system_function[function_count] = address; forwarder[function_count++] = table[i].to;
    }
    // Every image loaded now, then each one loaded later, before its code runs.
    _dyld_register_func_for_add_image(rebind_image);
}

extern "C" int ng_operator_new_forwarded(void) { return guest_new.load() != nullptr; }
extern "C" unsigned long ng_operator_new_rebound_slots(void) { return rebound_slots; }
extern "C" unsigned long ng_operator_new_rebound_images(void) { return rebound_images; }
