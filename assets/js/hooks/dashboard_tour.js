/**
 * DashboardTour
 *
 * Positions a spotlight + tooltip over the dashboard element whose
 * `data-tour` attribute matches the current step's `data-anchor`.
 *
 * State (current step, content) lives in the LiveView. This hook only:
 *   - gates on viewport size (>= 1024px)
 *   - locates the anchor element (with a short retry for late-loading DOM)
 *   - sizes the spotlight div over the anchor's bounding rect (+padding)
 *   - places the tooltip per `data-placement`, flipping and clamping it so it
 *     stays inside the viewport whatever the anchor's position
 *   - keeps both elements in sync on resize and scroll
 *   - moves keyboard focus to the card at each step, and back when the tour ends;
 *     when it opens under a dialog (an announcement), once that has closed
 *   - ends the tour on Escape, as the Skip button does
 *
 * The tour is not modal: the page behind it stays usable, so the hook takes
 * neither the focus nor Escape from a field being typed in or from a dialog or
 * menu that is open.
 */
import { TYPING } from "../calendar/shortcuts.js";

const ANCHOR_RETRY_MS = 100;
const OVERLAY_CHECK_MS = 100;
const ANCHOR_RETRY_TIMEOUT_MS = 1000;
const SPOTLIGHT_PADDING_PX = 8;
const TOOLTIP_GAP_PX = 12;
const MIN_VIEWPORT_PX = 1024;
const VIEWPORT_MARGIN_PX = 8;

// The class the overlay fades out with (`phx-remove` in TourOverlay).
const LEAVING_CLASS = "dashboard-tour--leaving";
// What may be open over the page. Most stay in it while closed, unrendered.
const OVERLAYS = '[role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"], dialog';

export const DashboardTour = {
  mounted() {
    if (this.viewportTooSmall()) {
      this.pushEvent("tour:viewport-too-small", {});
      return;
    }

    this.pushEvent("tour:shown", {});

    // Seed the step cache so the first real step change (not the initial paint,
    // which the overlay's CSS fade-in already covers) triggers a per-step fade.
    this.lastStep = this.el.dataset.step;

    this.onResize = () => {
      if (this.viewportTooSmall()) {
        this.pushEvent("tour:viewport-too-small", {});
        return;
      }
      this.position();
    };
    this.onScroll = () => this.position();
    window.addEventListener("resize", this.onResize, { passive: true });
    window.addEventListener("scroll", this.onScroll, { passive: true, capture: true });

    this.mountKeyboard();
    this.position({ scroll: true });
    this.focusCard();
    this.focusCardAfterOverlay();
  },

  updated() {
    const anchor = this.el.dataset.anchor;
    const placement = this.el.dataset.placement || "bottom";
    // The step's id, not its index: when a step is dropped while it shows, the
    // next one takes its place at the same index.
    const step = this.el.dataset.step;

    const stepChanged = step !== this.lastStep;
    const layoutUnchanged = anchor === this.lastAnchor && placement === this.lastPlacement;

    // Ignore unrelated LiveView patches: neither the step nor its anchor moved.
    if (!stepChanged && layoutUnchanged) return;

    if (stepChanged) {
      this.lastStep = step;
      this.beginStepEnter();
      this.focusCard();
    }

    this.position({ scroll: true });
  },

  // Hide the card instantly (no transition) so the new step's content does not
  // flash in at the old position. finishStepEnter() releases it once positioned.
  beginStepEnter() {
    this.stepEntering = true;
    const tooltip = this.el.querySelector(".dashboard-tour__tooltip");
    if (tooltip) tooltip.classList.add("is-entering");
  },

  finishStepEnter() {
    if (!this.stepEntering) return;
    this.stepEntering = false;
    const tooltip = this.el.querySelector(".dashboard-tour__tooltip");
    if (!tooltip) return;
    // Next frame: drop `is-entering` so the opacity transition fades the card in.
    requestAnimationFrame(() => tooltip.classList.remove("is-entering"));
  },

  destroyed() {
    clearInterval(this.overlayInterval);
    if (this.anchorInterval) {
      clearInterval(this.anchorInterval);
      this.anchorInterval = null;
    }
    if (this.rafId) {
      cancelAnimationFrame(this.rafId);
      this.rafId = null;
    }
    if (this.onResize) {
      window.removeEventListener("resize", this.onResize);
      window.removeEventListener("scroll", this.onScroll, { capture: true });
    }
    this.destroyKeyboard();
  },

  mountKeyboard() {
    // Whatever Escape closes may be gone by the time the key has bubbled up
    // here, so whether it was free is read before anything has handled it.
    this.onEscapeDown = (e) => {
      if (e.key !== "Escape") return;
      this.escapeIsFree = !e.repeat && !e.isComposing && !e.target?.closest?.(TYPING) && !this.overlayOpen();
    };
    this.onEscape = (e) => {
      if (e.key !== "Escape" || e.defaultPrevented || !this.escapeIsFree) return;
      this.pushEvent("tour:skip", {});
    };
    window.addEventListener("keydown", this.onEscapeDown, true);
    window.addEventListener("keydown", this.onEscape);

    // Where on the page focus last came into the card from, to hand it back to.
    // A dialog or menu handing it back as it closes is no such place.
    this.returnTo = null;
    this.onFocusIn = ({ relatedTarget: from }) => {
      if (from && !this.el.contains(from) && !from.closest(OVERLAYS)) this.returnTo = from;
    };
    this.el.addEventListener("focusin", this.onFocusIn);

    // The card stays in the page while it fades out, so focus is handed back
    // as the fade starts rather than when the hook is destroyed after it.
    this.leavingObserver = new MutationObserver(() => {
      if (!this.el.classList.contains(LEAVING_CLASS)) return;
      this.leavingObserver.disconnect();
      this.returnFocus();
    });
    this.leavingObserver.observe(this.el, { attributes: true, attributeFilter: ["class"] });
  },

  destroyKeyboard() {
    if (!this.leavingObserver) return;
    this.leavingObserver.disconnect();
    window.removeEventListener("keydown", this.onEscapeDown, true);
    window.removeEventListener("keydown", this.onEscape);
    this.el.removeEventListener("focusin", this.onFocusIn);
  },

  overlayOpen() {
    return [...document.querySelectorAll(OVERLAYS)].some((el) => !this.el.contains(el) && isRendered(el));
  },

  focusCard() {
    if (document.activeElement?.matches(TYPING) || this.overlayOpen()) return;
    this.el.querySelector(".dashboard-tour__tooltip")?.focus({ preventScroll: true });
  },

  // The first step may open under a dialog, which keeps the focus and fades
  // out before it is gone, so the card waits for that rather than for an event.
  focusCardAfterOverlay() {
    if (!this.overlayOpen()) return;
    this.overlayInterval = setInterval(() => {
      if (this.overlayOpen()) return;
      clearInterval(this.overlayInterval);
      this.focusCard();
    }, OVERLAY_CHECK_MS);
  },

  // Back to where focus was before the card had it, or to the page's heading
  // when that has gone or there was nothing. Focus the host has already moved
  // elsewhere stays there.
  returnFocus() {
    const active = document.activeElement;
    if (active && active !== document.body && !this.el.contains(active)) return;

    if (this.returnTo?.isConnected && isRendered(this.returnTo)) {
      this.returnTo.focus({ preventScroll: true });
      if (document.activeElement === this.returnTo) return;
    }

    const heading = document.querySelector("h1");
    if (!heading) return;
    // Set through LiveView, which keeps it when it patches the heading.
    if (!heading.hasAttribute("tabindex")) this.js().setAttribute(heading, "tabindex", "-1");
    heading.focus({ preventScroll: true });
  },

  viewportTooSmall() {
    return !window.matchMedia(`(min-width: ${MIN_VIEWPORT_PX}px)`).matches;
  },

  position({ scroll = false } = {}) {
    if (this.anchorInterval) {
      clearInterval(this.anchorInterval);
      this.anchorInterval = null;
    }
    if (this.rafId) {
      cancelAnimationFrame(this.rafId);
      this.rafId = null;
    }

    const anchor = this.el.dataset.anchor;
    const placement = this.el.dataset.placement || "bottom";

    if (!anchor) {
      this.applyCenteredLayout();
      return Promise.resolve();
    }

    return this.findAnchor(anchor)
      .then((target) => this.applySpotlightLayout(target, placement, scroll))
      .catch(() => this.pushEvent("tour:skip-step", { anchor }));
  },

  findAnchor(anchorName) {
    return new Promise((resolve, reject) => {
      const selector = `[data-tour="${anchorName}"]`;
      const found = document.querySelector(selector);
      if (found) {
        resolve(found);
        return;
      }

      const start = Date.now();
      this.anchorInterval = setInterval(() => {
        const el = document.querySelector(selector);
        if (el) {
          clearInterval(this.anchorInterval);
          this.anchorInterval = null;
          resolve(el);
        } else if (Date.now() - start > ANCHOR_RETRY_TIMEOUT_MS) {
          clearInterval(this.anchorInterval);
          this.anchorInterval = null;
          reject(new Error(`anchor "${anchorName}" not found`));
        }
      }, ANCHOR_RETRY_MS);
    });
  },

  applyCenteredLayout() {
    const backdrop = this.el.querySelector(".dashboard-tour__backdrop");
    const spotlight = this.el.querySelector(".dashboard-tour__spotlight");
    const tooltip = this.el.querySelector(".dashboard-tour__tooltip");
    if (!spotlight || !tooltip) return;

    if (backdrop) backdrop.style.display = "block";
    spotlight.style.display = "none";

    tooltip.style.position = "fixed";
    tooltip.style.left = "50%";
    tooltip.style.top = "50%";
    tooltip.style.transform = "translate(-50%, -50%)";

    // Record that we are now on a centered (anchorless) step. Without this the
    // cache keeps the previous anchored step's anchor/placement, so navigating
    // Back to centered then forward to the *same* anchored step would trip the
    // early-return in updated() and leave the spotlight unpositioned.
    this.lastAnchor = this.el.dataset.anchor;
    this.lastPlacement = this.el.dataset.placement || "bottom";
    this.finishStepEnter();
  },

  applySpotlightLayout(target, placement, scroll) {
    const backdrop = this.el.querySelector(".dashboard-tour__backdrop");
    const spotlight = this.el.querySelector(".dashboard-tour__spotlight");
    const tooltip = this.el.querySelector(".dashboard-tour__tooltip");
    if (!spotlight || !tooltip) return;

    if (backdrop) backdrop.style.display = "none";

    if (scroll) {
      target.scrollIntoView({ block: "center", inline: "center", behavior: "smooth" });
    }

    // Use an animation frame so the scroll has at least begun before measuring.
    this.rafId = requestAnimationFrame(() => {
      this.rafId = null;
      const rect = target.getBoundingClientRect();

      spotlight.style.display = "block";
      spotlight.style.position = "fixed";
      spotlight.style.top = `${rect.top - SPOTLIGHT_PADDING_PX}px`;
      spotlight.style.left = `${rect.left - SPOTLIGHT_PADDING_PX}px`;
      spotlight.style.width = `${rect.width + SPOTLIGHT_PADDING_PX * 2}px`;
      spotlight.style.height = `${rect.height + SPOTLIGHT_PADDING_PX * 2}px`;

      this.placeTooltip(tooltip, rect, placement);
      this.lastAnchor = this.el.dataset.anchor;
      this.lastPlacement = this.el.dataset.placement || "bottom";
      this.finishStepEnter();
    });
  },

  placeTooltip(tooltip, rect, placement) {
    tooltip.style.position = "fixed";
    // Cleared before measuring, and left cleared: the maths below works in
    // untranslated coordinates so the result can be clamped, which a
    // translate-based offset gives no way to do.
    tooltip.style.transform = "none";

    const { width, height } = tooltip.getBoundingClientRect();
    const resolved = this.resolvePlacement(rect, placement, width, height);
    const { top, left } = this.tooltipOrigin(rect, resolved, width, height);

    // Clamped unconditionally, after any flip. Flipping finds room on the
    // anchor's other side, but an anchor pinned against an edge or a card
    // taller than the viewport can still overflow, and a tooltip off-screen
    // is a tour the host cannot read or dismiss.
    tooltip.style.top = `${clamp(top, VIEWPORT_MARGIN_PX, window.innerHeight - height - VIEWPORT_MARGIN_PX)}px`;
    tooltip.style.left = `${clamp(left, VIEWPORT_MARGIN_PX, window.innerWidth - width - VIEWPORT_MARGIN_PX)}px`;
  },

  // Flips a cardinal placement to its opposite when the preferred side has no
  // room and the opposite does. `bottom_end` and anything unrecognised are
  // left alone and rely on the clamp.
  resolvePlacement(rect, placement, width, height) {
    const needsVertical = height + TOOLTIP_GAP_PX + VIEWPORT_MARGIN_PX;
    const needsHorizontal = width + TOOLTIP_GAP_PX + VIEWPORT_MARGIN_PX;

    const roomAbove = rect.top;
    const roomBelow = window.innerHeight - rect.bottom;
    const roomLeft = rect.left;
    const roomRight = window.innerWidth - rect.right;

    switch (placement) {
      case "top":
        return roomAbove < needsVertical && roomBelow >= needsVertical ? "bottom" : "top";
      case "bottom":
        return roomBelow < needsVertical && roomAbove >= needsVertical ? "top" : "bottom";
      case "left":
        return roomLeft < needsHorizontal && roomRight >= needsHorizontal ? "right" : "left";
      case "right":
        return roomRight < needsHorizontal && roomLeft >= needsHorizontal ? "left" : "right";
      default:
        return placement;
    }
  },

  // Top-left corner the tooltip would occupy for `placement`, before clamping.
  tooltipOrigin(rect, placement, width, height) {
    const centredX = rect.left + rect.width / 2 - width / 2;
    const centredY = rect.top + rect.height / 2 - height / 2;

    switch (placement) {
      case "top":
        return { top: rect.top - TOOLTIP_GAP_PX - height, left: centredX };
      case "left":
        return { top: centredY, left: rect.left - TOOLTIP_GAP_PX - width };
      case "right":
        return { top: centredY, left: rect.right + TOOLTIP_GAP_PX };
      case "bottom_end":
        return { top: rect.bottom + TOOLTIP_GAP_PX, left: rect.right - width };
      case "bottom":
      default:
        return { top: rect.bottom + TOOLTIP_GAP_PX, left: centredX };
    }
  },
};

function isRendered(el) {
  return el.getClientRects().length > 0;
}

// `max` falls below `min` when the tooltip is larger than the viewport allows;
// pinning to `min` then keeps the readable top-left corner on screen.
function clamp(value, min, max) {
  if (max < min) return min;
  return Math.min(Math.max(value, min), max);
}
