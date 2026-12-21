/** Pure viewport math for fitting the phone terminal to the stage and pinch zooming. */

export const ZOOM_MIN = 1;
export const ZOOM_MAX = 4;
export const FONT_STEP = 0.25;

/**
 * Largest font size in 0.25 px steps within [min, max] whose text fits `availableWidth`.
 * Returns `min` when even the minimum size does not fit.
 */
export function fitFontSize(
  cols: number,
  availableWidth: number,
  charWidthAt: (fontSize: number) => number,
  min = 4,
  max = 20
): number {
  if (!(max >= min)) return min;
  const steps = Math.floor((max - min) / FONT_STEP + 1e-9);
  for (let step = steps; step >= 0; step--) {
    const size = min + step * FONT_STEP;
    if (cols * charWidthAt(size) <= availableWidth) return size;
  }
  return min;
}

/** Clamp a zoom factor to the supported range. */
export function clampZoom(zoom: number, min = ZOOM_MIN, max = ZOOM_MAX): number {
  if (!Number.isFinite(zoom)) return min;
  if (zoom < min) return min;
  if (zoom > max) return max;
  return zoom;
}

/** Zoom ratio for a two-finger pinch from `startDistance` to `distance`. */
export function pinchZoom(startZoom: number, startDistance: number, distance: number): number {
  if (!(startDistance > 0)) return startZoom;
  return clampZoom((startZoom * distance) / startDistance);
}

/** Largest zoom factor whose scaled font size stays at or below `maxFontSize`. */
export function maxZoomForFit(fit: number, maxFontSize: number): number {
  if (!(fit > 0) || !Number.isFinite(fit) || !(maxFontSize > 0)) return ZOOM_MAX;
  return clampZoom(maxFontSize / fit);
}

/** Font size actually drawn for a fitted size at the given zoom. */
export function effectiveFontSize(fit: number, zoom: number, maxFontSize: number): number {
  return Math.min(maxFontSize, fit * zoom);
}

/** Height in CSS pixels hidden behind the on-screen keyboard (visual viewport bottom inset). */
export function keyboardInset(innerHeight: number, visualHeight: number, visualOffsetTop: number): number {
  const inset = innerHeight - (visualHeight + visualOffsetTop);
  return Number.isFinite(inset) ? Math.max(0, inset) : 0;
}
