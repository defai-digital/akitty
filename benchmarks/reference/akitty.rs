use akitty_vt::{Terminal, cell::Color};
#[unsafe(no_mangle)]
pub extern "C" fn create() -> *mut Terminal {
    let mut t = Terminal::new(120, 40, 1000).unwrap();
    t.enable_grapheme_support(true);
    Box::into_raw(Box::new(t))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn destroy(t: *mut Terminal) {
    drop(unsafe { Box::from_raw(t) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn feed(t: &mut Terminal, p: *const u8, n: usize) {
    t.feed(unsafe { std::slice::from_raw_parts(p, n) }, 0, |_| {});
}
#[unsafe(no_mangle)]
pub extern "C" fn state(t: &Terminal, out: &mut [u32; 4]) {
    *out = [
        t.cursor().col as _,
        t.cursor().row as _,
        t.screen().history.len() as _,
        t.modes.alternate as _,
    ];
}
#[unsafe(no_mangle)]
pub extern "C" fn cell(t: &Terminal, y: usize, x: usize, out: &mut [u32; 32]) -> usize {
    let c = &t.screen().rows[y].cells[x];
    out[0] = match c.style().fg {
        Color::Rgb([r, g, b]) => 0x1000000 | (r as u32) << 16 | (g as u32) << 8 | b as u32,
        Color::Indexed(i) => 0x2000000 + i as u32,
        _ => 0,
    };
    if c.width() == 0 {
        return 1;
    }
    let mut n = 1;
    for ch in c.text().chars() {
        out[n] = ch as u32;
        n += 1;
    }
    n
}
