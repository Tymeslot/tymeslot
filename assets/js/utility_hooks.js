// Utility hooks for LiveView
// Handles general utility functions like flash messages, scrolling, and focus

// How long a toast stays in view before it dismisses itself.
const FLASH_DISMISS_MS = 6000;

// Flash message hook for auto-dismiss functionality
export const Flash = {
  mounted() {
    this.timer = null;

    // A toast is fixed over the page, so on a phone or tablet it can sit on
    // the very field the user moves to after a save. While the focused field
    // lies under it, the toast steps aside (`.flash-yield`), and it comes back
    // once the focus leaves that field. Only closable toasts carry this hook;
    // the "Connection Lost" toast has its own and always stays.
    this.focused = document.activeElement;
    this.onFocusIn = (event) => {
      this.focused = event.target;
      this.yieldToFocus();
    };
    this.onFocusOut = (event) => {
      this.focused = event.relatedTarget;
      this.yieldToFocus();
    };
    // A phone's keyboard opening resizes the viewport and moves a
    // bottom-anchored toast up, possibly over the field just focused.
    this.onResize = () => this.yieldToFocus();
    document.addEventListener("focusin", this.onFocusIn);
    document.addEventListener("focusout", this.onFocusOut);
    window.addEventListener("resize", this.onResize);
    // Scrolling moves the focused field under a fixed toast, or out from it.
    document.addEventListener("scroll", this.onResize, { capture: true, passive: true });
    this.yieldToFocus();

    // Trigger mounted event for additional handling if needed
    window.dispatchEvent(new CustomEvent("flash:mounted", { 
      detail: { id: this.el.id } 
    }));
  },

  // A patch rewrites the class attribute from the server's markup.
  updated() {
    this.yieldToFocus();
  },

  // The dismissal counts only time the toast can be read: it waits while the
  // toast steps aside, and the toast gets its full time again once back, so a
  // result (an error above all) is never dismissed unseen.
  yieldToFocus() {
    const yielding = covers(this.el, this.focused);
    this.el.classList.toggle("flash-yield", yielding);

    if (yielding) {
      this.stopDismissal();
    } else if (!this.timer) {
      this.startDismissal();
    }
  },

  // Dismisses by running the flash's own dismiss command (its `phx-click`),
  // not by clicking it. A synthetic click bubbles to the window like a real
  // one, so every open dialog's `phx-click-away` reads it as a click outside
  // and closes: the dashboard's announcement modal among them, which then
  // marks its whole stack seen. A flash rendered without a close command has
  // no `phx-click` and stays.
  startDismissal() {
    this.timer = setTimeout(() => {
      this.timer = null;
      const dismiss = this.el.getAttribute("phx-click");

      if (this.el.dataset.close !== "false" && dismiss) {
        this.liveSocket.execJS(this.el, dismiss);
      }
    }, FLASH_DISMISS_MS);
  },

  stopDismissal() {
    clearTimeout(this.timer);
    this.timer = null;
  },

  destroyed() {
    this.stopDismissal();
    document.removeEventListener("focusin", this.onFocusIn);
    document.removeEventListener("focusout", this.onFocusOut);
    window.removeEventListener("resize", this.onResize);
    document.removeEventListener("scroll", this.onResize, { capture: true });
  }
};

// Whether `toast` lies over `field`, a form control the user is typing into.
// The toast keeps its box while it yields (only its opacity changes), so the
// answer does not flip as it fades.
const FIELD =
  "input, select, textarea, [contenteditable], [role='combobox'], [role='textbox'], [aria-haspopup='listbox']";

function covers(toast, field) {
  if (!field || !field.matches?.(FIELD) || toast.contains(field)) return false;
  if (toast.style.display === "none") return false;

  const a = toast.getBoundingClientRect();
  const b = field.getBoundingClientRect();
  return a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
}

// Connection status hook for LiveView disconnects.
// Shows the "Attempting to reconnect" toast on LiveView disconnects.
//
// We intentionally suppress it only for explicit OAuth link clicks (Google/GitHub),
// to avoid showing it while leaving the page, without masking real disconnects.
export const ConnectionStatus = {
  mounted() {
    this.showDelayMs = 5000;
    this.isDisconnected = false;
    this.pendingShowOnVisible = false;
    this.suppressedShowTimer = null;
    this.delayedShowTimer = null;
    this.hideTimer = null;

    // Ensure we start hidden (server renders with display: none)
    this.el.style.display = "none";
    this.el.classList.add("opacity-0", "translate-x-8");
    this.el.classList.remove("opacity-100", "translate-x-0");

    this.getSuppressUntil = () => {
      const v = window.__tymeslot_suppress_lv_disconnect_until;
      return typeof v === "number" ? v : 0;
    };

    this.isSuppressed = () => Date.now() < this.getSuppressUntil();

    this.scheduleShow = (delayMs) => {
      const delay = Math.max(0, delayMs);
      this.delayedShowTimer = setTimeout(() => {
        if (!this.isDisconnected) return;
        if (this.isSuppressed()) return;
        if (document.visibilityState === "hidden") {
          this.pendingShowOnVisible = true;
          return;
        }
        this.show();
      }, delay);
    };

    this.onVisibilityChange = () => {
      if (document.visibilityState !== "visible") return;
      if (!this.pendingShowOnVisible) return;
      this.pendingShowOnVisible = false;
      if (!this.isDisconnected) return;
      if (this.isSuppressed()) return;
      this.show();
    };

    this.onDisconnected = () => {
      this.isDisconnected = true;

      // If the user intentionally initiated an OAuth navigation, suppress
      // the toast briefly. If we're *still* disconnected after the suppression
      // window, show it (this preserves real issue visibility).
      clearTimeout(this.suppressedShowTimer);
      clearTimeout(this.delayedShowTimer);
      this.pendingShowOnVisible = false;

      if (this.isSuppressed()) {
        const delay = Math.max(0, this.getSuppressUntil() - Date.now()) + 10;
        this.suppressedShowTimer = setTimeout(() => {
          if (!this.isDisconnected) return;
          if (this.isSuppressed()) return;
          this.scheduleShow(this.showDelayMs);
        }, delay);

        return;
      }

      if (document.visibilityState === "hidden") return;
      this.scheduleShow(this.showDelayMs);
    };

    this.onConnected = () => {
      this.isDisconnected = false;
      clearTimeout(this.suppressedShowTimer);
      clearTimeout(this.delayedShowTimer);
      this.pendingShowOnVisible = false;
      this.hide();
    };

    this.el.addEventListener("tymeslot:lv-disconnected", this.onDisconnected);
    this.el.addEventListener("tymeslot:lv-connected", this.onConnected);
    document.addEventListener("visibilitychange", this.onVisibilityChange);
  },

  destroyed() {
    clearTimeout(this.suppressedShowTimer);
    clearTimeout(this.delayedShowTimer);
    clearTimeout(this.hideTimer);
    this.pendingShowOnVisible = false;
    this.el.removeEventListener("tymeslot:lv-disconnected", this.onDisconnected);
    this.el.removeEventListener("tymeslot:lv-connected", this.onConnected);
    document.removeEventListener("visibilitychange", this.onVisibilityChange);
  },

  show() {
    this.el.style.display = "";
    // next frame to allow transition
    requestAnimationFrame(() => {
      this.el.classList.remove("opacity-0", "translate-x-8");
      this.el.classList.add("opacity-100", "translate-x-0");
    });
  },

  hide() {
    this.el.classList.add("opacity-0", "translate-x-8");
    this.el.classList.remove("opacity-100", "translate-x-0");

    clearTimeout(this.hideTimer);
    this.hideTimer = setTimeout(() => {
      // Only fully hide if we are still connected (avoid hiding while disconnected).
      if (!this.isDisconnected) this.el.style.display = "none";
    }, 350);
  }
};

// Auto-scroll to slots on mobile and tablet when slots are loaded, and move
// keyboard focus into the slots region so a screen-reader / keyboard user who
// just picked a date is carried to the next step of the flow.
//
// Mounted on the shared slot list (`Shared.Components.SlotList`,
// `#slots-container.slot-list`), which every theme renders, so the selectors
// below follow that component's markup: change them together.
const SLOTS_LOADED_SELECTOR = '[data-slots-loaded]';
const SLOTS_HEADING_SELECTOR = '.slot-list__heading';
const FOCUS_SOURCE_SELECTOR = '[data-testid="calendar-day"], .week-day-cell';

export const AutoScrollToSlots = {
  mounted() {
    // `data-slots-loaded` carries the selected date once slots have
    // rendered (e.g. `data-slots-loaded="2026-09-01"`). Tracking that value
    // (rather than just its presence) lets us tell a genuine new slot load
    // apart from unrelated childList churn under this element — such as the
    // hour toggle expanding/collapsing its minutes panel — which mutates the
    // subtree without the loaded date ever changing.
    this.lastSlotsSignature = this.slotsSignature();

    this.handleSlotsUpdate = () => {
      this.manageFocus();

      // Skip auto-scroll when embedded in an iframe (modal handles its own viewport)
      if (document.documentElement.hasAttribute('data-embedded')) return;

      // Nor in the onboarding stage's frame, which shows the page from its
      // top, as the miniature it replaces did.
      if (document.documentElement.hasAttribute('data-preview-stage')) return;

      // A page that places the view itself opts out (SlotList's `auto_scroll`).
      if (this.el.dataset.autoScroll === 'off') return;

      // Scroll on mobile and tablet viewports (when layout is stacked)
      if (window.innerWidth < 1024) {
        // Check if slots have been loaded (not empty state)
        const hasSlots = this.el.querySelector(SLOTS_LOADED_SELECTOR) ||
                        this.el.querySelector('.animate-spin');

        const signature = this.slotsSignature();
        const isNewSlotsView = signature !== this.lastSlotsSignature;
        this.lastSlotsSignature = signature;

        if (hasSlots && isNewSlotsView) {
          // Small delay to ensure DOM is fully updated
          setTimeout(() => {
            this.el.scrollIntoView({
              behavior: 'smooth',
              block: 'start',
              inline: 'nearest'
            });
          }, 100);
        }
      }
    };

    // Observe changes to the slots container
    this.observer = new MutationObserver(this.handleSlotsUpdate);
    this.observer.observe(this.el, {
      childList: true,
      subtree: true
    });
  },

  // A cheap fingerprint of "what's currently shown" in the slots region,
  // used to distinguish a genuinely new slots view (a new date picked, or
  // slots finishing loading) from DOM churn that leaves the same view in
  // place (e.g. the hour toggle expanding/collapsing).
  slotsSignature() {
    const loaded = this.el.querySelector(SLOTS_LOADED_SELECTOR);
    if (loaded) return `loaded:${loaded.getAttribute('data-slots-loaded')}`;
    if (this.el.querySelector('.animate-spin')) return 'loading';
    return null;
  },

  // When the loaded slots appear, move focus to the "Available Times" heading —
  // but only if the user just activated a day (focus is still on a calendar day
  // button). This carries a keyboard user forward without stealing focus on the
  // initial page load or while they are interacting elsewhere on the page.
  manageFocus() {
    const loaded = this.el.querySelector(SLOTS_LOADED_SELECTOR);
    if (!loaded) {
      this.focusMoved = false;
      return;
    }
    if (this.focusMoved) return;

    const active = document.activeElement;
    const fromDay = active && active.closest &&
      active.closest(FOCUS_SOURCE_SELECTOR);
    if (!fromDay) return;

    const heading = this.el.querySelector(SLOTS_HEADING_SELECTOR);
    if (heading) {
      heading.focus();
      this.focusMoved = true;
    }
  },

  destroyed() {
    if (this.observer) {
      this.observer.disconnect();
    }
  }
};

// Auto-focus hook for input fields that need immediate focus
export const AutoFocus = {
  mounted() {
    // Focus the input element immediately
    this.el.focus();

    // Optional: Select all text if the input has a value
    if (this.el.value) {
      this.el.select();
    }
  }
};

// Re-focuses the descendant marked `autofocus` whenever this element's
// `data-state` attribute changes. Plain HTML `autofocus` only fires when a
// node is first inserted into the document; LiveView patches (e.g. switching
// between login/signup within the same view via push_patch) morph the
// existing node in place instead of recreating it, so the browser never
// re-runs its native autofocus handling. `updated()` fires on every patch
// touching this element's subtree, so we gate on `data-state` actually
// changing to avoid stealing focus back on every keystroke's validate round-trip.
export const AuthAutoFocus = {
  mounted() {
    this.lastState = this.el.dataset.state;
    this.focusTarget();
  },
  updated() {
    const state = this.el.dataset.state;
    if (state !== this.lastState) {
      this.lastState = state;
      this.focusTarget();
    }
  },
  focusTarget() {
    this.el.querySelector('[autofocus]')?.focus();
  }
};

// Scroll the whole page back to the top.
//
// The document is the scroll container (base.css), so `window.scrollTo` does
// the work; the explicit root resets also cover a page that makes <html> or
// <body> scroll on its own.
export function scrollPageToTop() {
  window.scrollTo({ top: 0, behavior: 'instant' });
  document.documentElement.scrollTop = 0;
  document.body.scrollTop = 0;
}

// Decide whether a LiveView `phx:navigate` event should reset scroll to the
// top. Only forward `navigate` redirects qualify: `patch` navigations keep
// their scroll position (filters, tabs, multi-step flows), and back/forward
// (`pop`) navigation lets LiveView restore the previously saved position.
export function shouldScrollToTopOnNavigate(detail) {
  return !detail.pop && !detail.patch;
}

// Reset scroll position to top when action changes (on navigation)
export const ScrollReset = {
  mounted() {
    this.currentAction = String(this.el.dataset.action || '');
    this.scrollToTop();
  },

  updated() {
    const newAction = String(this.el.dataset.action || '');
    const currentActionStr = String(this.currentAction || '');

    if (newAction !== currentActionStr) {
      this.currentAction = newAction;
      this.scrollToTop();
    }
  },

  scrollToTop() {
    // Check if we should scroll the window (for full-page views) or the element
    const scrollWindow = this.el.dataset.scrollWindow === 'true' ||
                        this.el.scrollHeight <= this.el.clientHeight;

    if (scrollWindow) {
      scrollPageToTop();
    } else {
      // If the element has a scroll height, reset its scroll
      this.el.scrollTop = 0;
    }
  }
};

// Copy text to clipboard and show feedback
export const CopyOnClick = {
  mounted() {
    this.el.addEventListener("click", () => {
      const text = this.el.dataset.copyText;
      if (!text) return;

      if (navigator.clipboard) {
        navigator.clipboard.writeText(text).then(() => {
          this.showFeedback();
        }).catch(err => {
          console.error("Failed to copy:", err);
          this.showFeedback("Failed to copy to clipboard");
        });
      } else {
        // Fallback or error notification
        this.showFeedback("Clipboard access unavailable");
      }
    });
  },

  showFeedback(message) {
    // Dispatch a custom event that can be listened to for showing notifications
    // This allows for zero-roundtrip feedback
    const event = new CustomEvent("tymeslot:clip-copy", {
      detail: { message: message || this.el.dataset.copyFeedback || "Copied to clipboard!" }
    });
    window.dispatchEvent(event);

    // If there's a specific feedback element, show it
    const feedbackId = this.el.dataset.feedbackId;
    if (feedbackId) {
      const feedbackEl = document.getElementById(feedbackId);
      if (feedbackEl) {
        feedbackEl.classList.remove("hidden");
        setTimeout(() => feedbackEl.classList.add("hidden"), 2000);
      }
    }
  }
};
