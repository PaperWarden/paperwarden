#include <stddef.h>
#include <stdint.h>
size_t trial_render(const char *library, const uint8_t *input, size_t length, uint8_t *output, size_t capacity,
                    uint64_t limit_ms, char *buffer, size_t size);
size_t trial_qpdf(const uint8_t *input, size_t length, uint8_t *output, size_t capacity, char *buffer, size_t size);

// For shared memory: the compiler may not leave these out.
static inline int64_t shared_read(const void *at) { return *(const volatile int64_t *)at; }
static inline void shared_write(void *at, int64_t value) { *(volatile int64_t *)at = value; }
