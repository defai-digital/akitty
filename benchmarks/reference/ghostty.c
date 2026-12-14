#include <stdlib.h>
#include <string.h>
#include <ghostty/vt.h>

static void check(GhosttyResult result) {
    if (result != GHOSTTY_SUCCESS)
        abort();
}

bool verify_build(const char *expected) {
    GhosttyString version;
    GhosttyOptimizeMode mode;
    bool simd;
    check(ghostty_build_info(GHOSTTY_BUILD_INFO_VERSION_STRING, &version));
    check(ghostty_build_info(GHOSTTY_BUILD_INFO_OPTIMIZE, &mode));
    check(ghostty_build_info(GHOSTTY_BUILD_INFO_SIMD, &simd));
    return simd && mode == GHOSTTY_OPTIMIZE_RELEASE_FAST && version.len == strlen(expected) &&
           memcmp(version.ptr, expected, version.len) == 0;
}


void *create(void) {
    GhosttyTerminal t;
    check(ghostty_terminal_new(NULL, &t, 120, 40));
    size_t rows = 1000;
    check(ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &rows));
    ghostty_terminal_vt_write(t, (uint8_t *)"\033[?2027h", 8);
    return t;
}
void destroy(void *t) { ghostty_terminal_free(t); }
void feed(void *t, const uint8_t *p, size_t n) { ghostty_terminal_vt_write(t, p, n); }
void state(void *t, uint32_t *out) {
    uint16_t x, y;
    size_t h;
    GhosttyTerminalScreen s;
    check(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x));
    check(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y));
    check(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &h));
    check(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &s));
    out[0] = x;
    out[1] = y;
    out[2] = h;
    out[3] = s;
}
size_t cell(void *t, size_t y, size_t x, uint32_t *out) {
    GhosttyGridRef ref = {0};
    GhosttyPoint p = {.tag = GHOSTTY_POINT_TAG_ACTIVE, .value = {.coordinate = {.x = x, .y = y}}};
    check(ghostty_terminal_grid_ref(t, p, &ref));
    GhosttyStyle style = {0};
    check(ghostty_grid_ref_style(&ref, &style));
    GhosttyColorRgb c = style.fg_color.value.rgb;
    if (style.fg_color.tag == GHOSTTY_STYLE_COLOR_RGB)
        out[0] = 0x1000000 | (c.r << 16) | (c.g << 8) | c.b;
    if (style.fg_color.tag == GHOSTTY_STYLE_COLOR_PALETTE)
        out[0] = 0x2000000 | style.fg_color.value.palette;
    size_t count = 0;
    check(ghostty_grid_ref_graphemes(&ref, out + 1, 31, &count));
    return count + 1;
}
