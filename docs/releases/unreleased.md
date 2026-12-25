# Unreleased

- AkiTTY Web repaints complex-glyph rows correctly after bitmap scroll reuse, clears the whole canvas at low device-pixel ratios, and keeps keyboard focus in the terminal textarea during selection.
- Web output reading stops at a truncated newest row without inserting discontinuous older text, and empty reply-read limits leave queued terminal replies intact.
- Remote Control drops replaced grapheme data, classifies blank and short padded lines as text, and suppresses the ready callback when a connection closes during key derivation.
- OSC 8 links retain their sequence identity across soft wraps, so adjacent same-target links keep separate hover ranges.
