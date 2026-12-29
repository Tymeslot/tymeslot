/**
 * Tests for the CalendarCanvas hook when the organiser changes their time zone
 * in another tab: the grid is redrawn from London to New York, five hours
 * earlier, while something read off it in London time is still in hand.
 */
import { afterEach, describe, expect, test } from "vitest";
import { block, event, mountHook, payload, pushes, settings, unmountAll } from "./canvas_harness.js";

afterEach(unmountAll);

const label = (el) => el.querySelector("[data-bookable-label]");
const blockButton = () => document.querySelector("#calendar-bookable-explainer [data-bookable-block]");
const press = (key) => document.activeElement.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
const pointer = (target, type, x, y, buttons = 1) => target.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons }));

const layer = (timezone, start, end) => ({ on: true, meeting_type: { id: 1, name: "Intro call" }, windows: [{ start, end }], next: null, error: false, timezone });
const londonLayer = layer("Europe/London", "2026-10-15T14:00", "2026-10-15T17:00");
const newYorkLayer = layer("America/New_York", "2026-10-15T09:00", "2026-10-15T12:00");
const newYork = payload({
  now: "2026-10-14T03:30",
  settings: { ...settings, timezone: "America/New_York", timezone_label: "New York, United States" },
  events: [event("event-1", "Design review", "2026-10-14T06:00", "2026-10-14T07:00")],
});

function mountWithLayer() {
  const mounted = mountHook();
  mounted.handlers["calendar:bookable"](londonLayer);
  return mounted;
}

describe("Block this time names the zone its window was labelled in", () => {
  const london = [{ start: "2026-10-15T14:00", end: "2026-10-15T17:00", timezone: "Europe/London" }];

  test("when the explainer was open through the change", () => {
    const { el, hook, handlers } = mountWithLayer();
    label(el).click();
    handlers["calendar:events"](newYork);
    handlers["calendar:bookable"](newYorkLayer);

    blockButton().click();

    expect(pushes(hook, "calendar:block")).toEqual(london);
  });

  test("when it was opened before the layer followed the events", () => {
    const { el, hook, handlers } = mountWithLayer();
    handlers["calendar:events"](newYork);
    label(el).click();

    blockButton().click();

    expect(pushes(hook, "calendar:block")).toEqual(london);
  });

  test("when it was opened after the change", () => {
    const { el, hook, handlers } = mountWithLayer();
    handlers["calendar:events"](newYork);
    handlers["calendar:bookable"](newYorkLayer);
    label(el).click();

    blockButton().click();

    expect(pushes(hook, "calendar:block")).toEqual([{ start: "2026-10-15T09:00", end: "2026-10-15T12:00", timezone: "America/New_York" }]);
  });
});

test("a keyboard move ends, saying where the event stays in the new zone", () => {
  const { el, hook, handlers, live } = mountHook();
  block(el, "event-1").focus();
  press("m");
  press("ArrowDown");

  handlers["calendar:events"](newYork);

  expect(live.textContent).toBe("Move cancelled. Design review stays at Wed 14 Oct, 06:00 to 07:00.");
  expect(block(el, "event-1").classList.contains("is-moving")).toBe(false);
  press("Enter");
  expect(pushes(hook, "calendar:move")).toEqual([]);
});

test("a drag ends without moving anything, and the grid is redrawn", () => {
  const { el, hook, handlers } = mountHook();
  pointer(block(el, "event-1"), "pointerdown", 10, 600);
  pointer(el, "pointermove", 10, 652);
  expect(hook.drag).toBeTruthy();

  handlers["calendar:events"](newYork);
  pointer(el, "pointermove", 10, 704);
  pointer(el, "pointerup", 10, 704, 0);

  expect(pushes(hook, "calendar:move")).toEqual([]);
  expect(hook.cache.events.get("event-1").start).toBe("2026-10-14T06:00");
  expect(block(el, "event-1").textContent).toContain("06:00");
});

test("a span being drawn is dropped rather than started as a draft", () => {
  const { el, hook, handlers } = mountHook();
  const column = el.querySelector('.cal-col[data-day="2026-10-16"]');
  pointer(column, "pointerdown", 10, 400);
  pointer(column, "pointermove", 10, 460);
  expect(hook.createDrag).toBeTruthy();

  handlers["calendar:events"](newYork);
  pointer(el, "pointerup", 10, 460, 0);

  expect(el.querySelector(".is-drawing")).toBeNull();
  expect(hook.draft).toBeNull();
});

test("a payload in the same zone leaves a keyboard move alone", () => {
  const { el, hook, handlers } = mountHook();
  block(el, "event-1").focus();
  press("m");
  handlers["calendar:events"](payload());
  expect(hook.moving).toBeTruthy();
});
