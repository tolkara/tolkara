// The host's operator new and delete forward to an application's own once the
// loader has adopted them (runtime/GuestOperatorNew.cpp): what libc++ allocates
// afterwards comes from the application's functions, and what was allocated
// before never reaches its operator delete.
#include "GuestOperatorNew.h"
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <malloc/malloc.h>
#include <new>
#include <string>
#include <vector>

// An application's allocator in the shape of the one that prompted this: a
// header before each object, so the object is never the start of a malloc block.
static long guest_news, guest_deletes, guest_foreign;
static const unsigned long long MAGIC = 0x746f6c6b61726121ULL;
static void *guest_new(size_t size) {
    unsigned long long *block = (unsigned long long *)malloc(size + 16);
    block[0] = MAGIC; block[1] = size; guest_news++;
    return block + 2;
}
static void *guest_new_nothrow(size_t size, const void *) { return guest_new(size); }
static void guest_delete(void *pointer) {
    unsigned long long *block = (unsigned long long *)pointer - 2;
    if (block[0] != MAGIC) { guest_foreign++; return; }   // would be heap corruption in a real one
    block[0] = 0; guest_deletes++; free(block);
}

int main() {
    // Before adoption: plain malloc blocks.
    std::string *early = new std::string(200, 'e');
    void *early_raw = operator new(64);
    assert(malloc_size(early_raw) >= 64 && !ng_operator_new_forwarded());
    // Half a pair is not adopted.
    ng_operator_new_adopt((void *)guest_new, nullptr, nullptr, nullptr, nullptr);
    assert(!ng_operator_new_forwarded());
    ng_operator_new_adopt((void *)guest_new, nullptr, (void *)guest_new_nothrow, (void *)guest_delete, nullptr);
    assert(ng_operator_new_forwarded());
    // After: libc++'s own allocations (a string growing inside libc++) use the application's.
    long before = guest_news;
    std::string *late = new std::string();
    late->append(1000, 'l'); late->resize(5000, 'x');
    std::vector<int> *numbers = new std::vector<int>(1000, 7);
    assert(guest_news >= before + 4);
    void *nothrow = operator new(32, std::nothrow), *array = operator new[](48);
    assert(!malloc_size(nothrow) && !malloc_size(array));
    // What was allocated before goes back to malloc, never to the application's delete.
    long deletes = guest_deletes;
    delete early; operator delete(early_raw);
    assert(guest_deletes == deletes && !guest_foreign);
    // What the application's new made goes to its delete.
    delete late; delete numbers; operator delete(nothrow); operator delete[](array);
    assert(guest_deletes >= deletes + 5 && !guest_foreign);
    // An empty array: the application gets a request for a byte, so its header
    // never puts the object at the start of the next smallest malloc block.
    for (int i = 0; i < 2000; i++) {
        char *empty = new char[0];
        assert(!malloc_size(empty));
        delete[] empty;
    }
    assert(!guest_foreign);
    // A second adoption changes nothing.
    ng_operator_new_adopt((void *)malloc, nullptr, nullptr, (void *)free, nullptr);
    void *still = operator new(16);
    assert(!malloc_size(still)); operator delete(still);
    printf("PASS: operator new and delete forwarded to an application's own after adoption; earlier blocks returned to malloc\n");
    return 0;
}
