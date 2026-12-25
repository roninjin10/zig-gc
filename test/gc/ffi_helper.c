/* Compiled by the system C compiler and linked into ffi_c.zig. Needs no libc. */
#include <stddef.h>
#include <stdint.h>

struct record {
    uint64_t id;
    struct record *next;
    uint8_t text[24];
};

/* Zero-initialised and initialised writable data of a C object file. */
static struct record *registered;
static struct { uint64_t magic; struct record *record; } initialised = { 42, NULL };

struct record *ffi_identity(struct record *r) { return r; }

void ffi_register(struct record *r) {
    r->next = registered;
    registered = r;
}

struct record *ffi_registered(void) { return registered; }

void ffi_keep(struct record *r) { initialised.record = r; }
struct record *ffi_kept(void) { return initialised.magic == 42 ? initialised.record : NULL; }

uint64_t ffi_sum(const uint64_t *items, size_t len) {
    uint64_t sum = 0;
    for (size_t i = 0; i < len; i++) sum += items[i];
    return sum;
}

/* Holds the only reference in this frame while the callback runs a collection. */
uint64_t ffi_with_callback(struct record *(*make)(uint64_t), void (*callback)(void), uint64_t id) {
    struct record *volatile only = make(id);
    callback();
    return only->id;
}
