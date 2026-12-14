// Both adapters use this loop. Only feed calls are timed.
#include <assert.h>
#include <stdint.h>
#include <time.h>

void *create(void);
void destroy(void *);
void feed(void *, const uint8_t *, size_t);
void state(void *, uint32_t *);
size_t cell(void *, size_t, size_t, uint32_t *);

// Output contains the grid state, word count and one length-prefixed record
// per visible cell. Each record contains the foreground and the Unicode scalars.
uint64_t measure(const uint8_t *p, size_t n, int grids, int rounds, uint32_t *out) {
    uint64_t ns = 0;
    for (int i = 0; i < grids; i++) {
        void *t = create();
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int j = 0; j < rounds; j++)
            feed(t, p, n);
        ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        if (i == grids - 1) {
            state(t, out);
            size_t used = 5;
            for (int y = 0; y < 40; y++) {
                for (int x = 0; x < 120; x++) {
                    uint32_t buf[32] = {0};
                    size_t count = cell(t, y, x, buf);
                    assert(count > 0 && count <= 32);
                    // Normalize empty cells and wide placeholders to a space.
                    if (count == 1)
                        buf[count++] = 32;
                    out[used++] = count;
                    for (size_t k = 0; k < count; k++)
                        out[used++] = buf[k];
                }
            }
            out[4] = used;
        }
        destroy(t);
    }
    return ns;
}
