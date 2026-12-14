// What ended the process when a C++ exception found no handler.
//
// libc++abi names only the exception's type. Its message, how far the unwinder
// could walk and how far the frame-pointer chain goes say whether a handler
// was missing or the walk stopped short of one. Our own process's state only:
// addresses and the message the program put in its exception.
#include <exception>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <unwind.h>
#include <execinfo.h>

extern "C" void ng_network_ring_dump(void);
namespace {
struct Walk { unsigned count; uintptr_t last; uintptr_t pcs[40]; };
_Unwind_Reason_Code step(struct _Unwind_Context *context, void *argument) {
    Walk *walk = static_cast<Walk *>(argument);
    uintptr_t pc = _Unwind_GetIP(context);
    if (walk->count < 40) walk->pcs[walk->count] = pc;
    walk->count++; walk->last = pc;
    return _URC_NO_REASON;
}
std::terminate_handler previous;
void report() {
    if (std::exception_ptr current = std::current_exception()) {
        try { std::rethrow_exception(current); }
        catch (const std::exception &e) { std::fprintf(stderr, "[native] uncaught C++ exception, message: %s\n", e.what()); }
        catch (...) { std::fprintf(stderr, "[native] uncaught C++ exception without a standard message\n"); }
    } else std::fprintf(stderr, "[native] std::terminate without an exception\n");
    Walk walk = {};
    _Unwind_Backtrace(step, &walk);
    void *frames[64]; int depth = backtrace(frames, 64);
    std::fprintf(stderr, "[native] unwinder walked %u frames (last pc %#lx), frame-pointer chain has %d\n",
                 walk.count, (unsigned long)walk.last, depth);
    for (unsigned i = 0; i < walk.count && i < 40; i++) std::fprintf(stderr, "[native] unwound frame %u pc=%#lx\n", i, (unsigned long)walk.pcs[i]);
    for (int i = 0; i < depth; i++) std::fprintf(stderr, "[native] chained frame %d pc=%#lx\n", i, (unsigned long)(uintptr_t)frames[i]);
    ng_network_ring_dump();
    std::fflush(stderr);
    if (previous) previous();
    std::abort();
}
}
extern "C" void ng_install_terminate_report(void) { previous = std::set_terminate(report); }
