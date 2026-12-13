#pragma once
// An application's own global operator new and delete, applied to the system's
// libraries as dyld does on macOS (GuestOperatorNew.cpp). The loader calls
// ng_operator_new_adopt once before any application code runs, with the
// application's functions or NULL for those it does not define; without the
// plain new and delete pair nothing changes.
#ifdef __cplusplus
extern "C" {
#endif
void ng_operator_new_adopt(void *new_function, void *new_array, void *new_nothrow,
                           void *delete_function, void *delete_array);
int ng_operator_new_forwarded(void);
// How many pointer slots, in how many system images, were pointed at the forwarders.
unsigned long ng_operator_new_rebound_slots(void);
unsigned long ng_operator_new_rebound_images(void);
#ifdef __cplusplus
}
#endif
