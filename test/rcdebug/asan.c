// A program with AddressSanitizer that uses the runtime of `-rcdebug`, as C in a Go program
// will. It reads a string, and with an argument it does so again after its release.
#include <stdint.h>
#include <stdio.h>

struct string {
    const char *ptr;
    uint64_t len;
};

struct string zgo_rune_to_string(int64_t rune);
void zgo_release(const void *address);
int64_t zgo_argument_count(void);

// What the compiler makes for a program.
const struct {
    const void *ptr;
    uint64_t len;
} zgo_functions;
const uint64_t zgo_stack_size = 256 << 10;

void zgo_clear_variables(void) {}
// Nothing here panics.
void zgo_make_error(void) {}
void zgo_text_of(void) {}
void zgo_call_timer(void) {}

void zgo_main(void) {
    struct string text = zgo_rune_to_string('x');
    printf("%c\n", text.ptr[0]);
    fflush(stdout);
    zgo_release(text.ptr);
    if (zgo_argument_count() > 1)
        printf("%c\n", text.ptr[0]);
}
