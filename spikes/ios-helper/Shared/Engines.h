#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

size_t trial_make(const char *tool, const char *kind, size_t size, uint8_t *output, size_t capacity, size_t *lengths,
                  uint32_t *page_count);
size_t trial_tool(const char *tool, const char *library, const uint8_t *input, const size_t *lengths, size_t count,
                  uint32_t page_count, bool in_place, uint8_t *output, size_t capacity, char *buffer, size_t size);

// For shared memory: the compiler may not leave these out.
static inline int64_t shared_read(const void *at) { return *(const volatile int64_t *)at; }
static inline void shared_write(void *at, int64_t value) { *(volatile int64_t *)at = value; }
