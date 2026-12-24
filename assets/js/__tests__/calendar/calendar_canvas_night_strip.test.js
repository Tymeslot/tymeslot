/**
 * Tests that a tap on the folded grid lands on the time drawn under it: the
 * night strip is 44px on a phone and 28px wider, and the CalendarCanvas hook
 * must read the height the grid was drawn with.
 */
import { afterEach, describe, expect, test, vi } from "vitest";
import { mockViewport, mountHook, payload, settings, unmountAll } from "./canvas_harness.js";

const folded = () => payload({ settings: { ...settings, fold_night: true }, events: [] });
const stripOf = (el) => el.querySelector(".cal-grid").style.getPropertyValue("--cal-strip");

// Clicks the first day column `y` pixels down and returns the draft's start,
// or null when nothing was drafted. Columns are 100px wide from x = 0.
function draftAt(el, y) {
  const cols = el.querySelector(".cal-cols");
  const columns = [...cols.querySelectorAll(".cal-col")];
  cols.getBoundingClientRect = () => ({ left: 0, top: 0, width: 100 * columns.length });
  columns[0].dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, clientX: 50, clientY: y }));
  return el.querySelector("[data-draft-id] .cal-ev-time")?.textContent ?? null;
}

// Where the grid drew the hour's label, in pixels from the day's top.
const drawnAt = (el, label) => parseFloat([...el.querySelectorAll(".cal-hour")].find((hour) => hour.textContent === label).style.top);

afterEach(() => {
  unmountAll();
  vi.useRealTimers();
});

describe.each([
  ["on a phone", true, 44],
  ["on a wide screen", false, 28],
])("%s", (_name, phone, strip) => {
  test("a tap on a drawn hour drafts an event at that hour", () => {
    mockViewport(phone);
    const { el } = mountHook(folded());

    expect(stripOf(el)).toBe(`${strip}px`);
    expect(draftAt(el, drawnAt(el, "10:00"))).toBe("10:00");
  });

  test("a tap anywhere on the folded strip drafts nothing", () => {
    mockViewport(phone);
    const { el } = mountHook(folded());

    expect(draftAt(el, strip - 1)).toBeNull();
  });
});

test("a width that crosses into phone mode redraws the strip, and taps follow it", () => {
  vi.useFakeTimers();
  const viewport = mockViewport(false);
  const { el } = mountHook(folded());
  expect(stripOf(el)).toBe("28px");

  viewport.set(true);
  vi.advanceTimersByTime(200);

  expect(stripOf(el)).toBe("44px");
  expect(draftAt(el, drawnAt(el, "10:00"))).toBe("10:00");
});

test("before that redraw, a tap still reads the grid as it is drawn", () => {
  mockViewport(false);
  const { el, hook } = mountHook(folded());

  hook.phone = true;

  expect(hook.currentScale().strip).toBe(28);
  expect(draftAt(el, drawnAt(el, "10:00"))).toBe("10:00");
});
