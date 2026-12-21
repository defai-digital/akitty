import { describe, expect, test } from 'vitest';
import {
  clampZoom,
  effectiveFontSize,
  fitFontSize,
  keyboardInset,
  maxZoomForFit,
  pinchZoom,
} from './viewport';

const fakeCharWidth = (size: number): number => Math.ceil(size * 0.6);

describe('fitFontSize', () => {
  test('picks the largest quarter-pixel size that fits', () => {
    // 80 columns * ceil(size * 0.6) <= 400 means ceil(size * 0.6) <= 5, so size <= 8.333...
    expect(fitFontSize(80, 400, fakeCharWidth)).toBe(8.25);
    // 40 columns with a 1 px per px measure: largest quarter step <= 10.
    expect(fitFontSize(40, 400, (size) => size)).toBe(10);
    expect(fitFontSize(1, 10.1, (size) => size)).toBe(10);
    expect(fitFontSize(1, 10.25, (size) => size)).toBe(10.25);
  });

  test('caps at max and floors at min when even min does not fit', () => {
    expect(fitFontSize(2, 10000, fakeCharWidth)).toBe(20);
    expect(fitFontSize(1000, 10, fakeCharWidth)).toBe(4);
    expect(fitFontSize(100, 0, (size) => size)).toBe(4);
  });

  test('honours custom min and max bounds', () => {
    expect(fitFontSize(1, 10000, (size) => size, 6, 12)).toBe(12);
    expect(fitFontSize(1000, 5000, (size) => size, 6, 12)).toBe(6);
    expect(fitFontSize(10, 15, (size) => size, 6, 12)).toBe(6);
  });

  test('stays well under a hundred measurements', () => {
    let calls = 0;
    const measured = (size: number): number => {
      calls++;
      return fakeCharWidth(size);
    };
    expect(fitFontSize(500, 0, measured)).toBe(4);
    expect(calls).toBeLessThanOrEqual(100);
  });
});

describe('clampZoom', () => {
  test('clamps to the default 1..4 range', () => {
    expect(clampZoom(0.5)).toBe(1);
    expect(clampZoom(1)).toBe(1);
    expect(clampZoom(2.5)).toBe(2.5);
    expect(clampZoom(4)).toBe(4);
    expect(clampZoom(9)).toBe(4);
  });

  test('honours custom bounds and non-finite input', () => {
    expect(clampZoom(0, 2, 3)).toBe(2);
    expect(clampZoom(5, 2, 3)).toBe(3);
    expect(clampZoom(Number.NaN)).toBe(1);
    expect(clampZoom(Number.POSITIVE_INFINITY)).toBe(1);
  });
});

describe('pinchZoom', () => {
  test('scales the starting zoom by the finger distance ratio', () => {
    expect(pinchZoom(2, 100, 150)).toBe(3);
    expect(pinchZoom(2, 100, 50)).toBe(1);
    expect(pinchZoom(1.5, 80, 120)).toBe(2.25);
    expect(pinchZoom(3, 100, 1000)).toBe(4);
    expect(pinchZoom(2, 100, 0)).toBe(1);
  });

  test('returns the starting zoom when the starting distance is not positive', () => {
    expect(pinchZoom(2, 0, 200)).toBe(2);
    expect(pinchZoom(2.5, -10, 200)).toBe(2.5);
  });
});

describe('maxZoomForFit', () => {
  test('caps zoom so the scaled font size stays within the maximum', () => {
    expect(maxZoomForFit(20, 40)).toBe(2);
    expect(maxZoomForFit(12, 40)).toBeCloseTo(40 / 12);
    expect(maxZoomForFit(8, 40)).toBe(4);
    expect(maxZoomForFit(0, 40)).toBe(4);
    expect(maxZoomForFit(Number.NaN, 40)).toBe(4);
  });
});

describe('effectiveFontSize', () => {
  test('limits the scaled font size to the maximum', () => {
    expect(effectiveFontSize(10, 2, 40)).toBe(20);
    expect(effectiveFontSize(20, 3, 40)).toBe(40);
    expect(effectiveFontSize(8, 1.5, 40)).toBe(12);
  });
});

describe('keyboardInset', () => {
  test('measures the gap between the layout and visual viewport bottoms', () => {
    expect(keyboardInset(800, 700, 0)).toBe(100);
    expect(keyboardInset(800, 400, 50)).toBe(350);
    expect(keyboardInset(800, 800, 0)).toBe(0);
    expect(keyboardInset(800, 700, 200)).toBe(0);
    expect(keyboardInset(0, 0, 0)).toBe(0);
    expect(keyboardInset(800, Number.NaN, 0)).toBe(0);
  });
});
