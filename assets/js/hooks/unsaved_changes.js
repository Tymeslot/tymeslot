/**
 * Unsaved changes: guards typed text the server has not confirmed as stored.
 *
 * The element is dirty from the first keystroke until the server pushes
 * `autosave:clean` for it (`TymeslotWeb.Components.Dashboard.Autosave.clean/2`):
 * after a save, or when the value turned out to be unchanged. A field the
 * server refused stays dirty, so its text is not lost without a warning.
 * Typing again before the server answers keeps it dirty: the answer only
 * covers what had been sent.
 *
 * While dirty, closing or reloading the tab asks first. Beyond that, the
 * element is one of two kinds:
 *
 *   * An autosaving form sends a field when it loses focus, and every way
 *     out of the page inside the app (a link, a sidebar entry) takes the
 *     focus first, so the tab is all there is to guard.
 *
 *   * An explicit-submit editor (`data-leave-event`) sends only on submit,
 *     so following a LiveView link elsewhere, or the browser's Back or
 *     Forward button, would drop what was typed. The click, or the history
 *     step through LiveView's cancellable `phx:before-navigate`, is held
 *     and the named event pushed to `data-leave-target` (a `@myself`, or
 *     this element's own component when absent). The server saves or asks,
 *     and pushes `unsaved:proceed` once the way is clear, which follows the
 *     held link or takes the held step again.
 *
 * Either way, leaving a field counts as sending it: a `phx-change` the
 * editor debounces is dispatched on blur, so the server holds the draft
 * from then on, and a save it starts itself (on leaving, or on another
 * control of the editor) covers what was typed. Leaving a field never makes
 * the element clean on its own; only the server's `autosave:clean` does.
 */

// Set while a held link is followed, so that no guard holds it again.
let proceeding = false;
// Where a held history step taken again leads, until its own
// `phx:before-navigate` arrives, which is later, once the browser has moved.
// Matching the address means a step that never arrives lets no other one by.
let steppingTo = null;

export const UnsavedChanges = {
  mounted() {
    this.edits = 0;
    this.sent = 0;
    this.dirty = false;
    this.held = null;

    const leaveEvent = this.el.dataset.leaveEvent;

    this.onInput = () => {
      this.edits += 1;
      this.dirty = true;
    };
    this.onSend = () => {
      this.sent = this.edits;
    };
    this.onBeforeUnload = (event) => {
      if (!this.dirty) return;
      event.preventDefault();
      // Older browsers show the prompt only when returnValue is set.
      event.returnValue = "";
    };
    this.onClick = (event) => {
      const link = leavingLink(event, this.el);
      if (!link || !this.dirty || proceeding || event.defaultPrevented) return;

      // LiveView follows links from a bubbling listener on window, so
      // stopping the click here keeps the page where it is.
      event.preventDefault();
      event.stopPropagation();
      this.held = { link };
      this.pushEventTo(this.el.dataset.leaveTarget || this.el, leaveEvent, {});
    };
    // Links are held on click, above; this holds Back and Forward. LiveView
    // puts the history entry back itself when the navigation is cancelled.
    this.onBeforeNavigate = (event) => {
      if (!event.detail.pop) return;
      if (steppingTo === event.detail.href) {
        // Cleared once every editor's listener has seen this event, so that
        // a second dirty editor does not hold the step either.
        queueMicrotask(() => {
          steppingTo = null;
        });
        return;
      }
      if (!this.dirty || event.defaultPrevented) return;

      event.preventDefault();
      this.held = { href: event.detail.href, step: heldStep(event.detail.direction) };
      this.pushEventTo(this.el.dataset.leaveTarget || this.el, leaveEvent, {});
    };

    this.el.addEventListener("input", this.onInput);
    this.el.addEventListener("submit", this.onSend);
    window.addEventListener("beforeunload", this.onBeforeUnload);

    this.el.addEventListener("focusout", this.onSend);
    if (leaveEvent) {
      document.addEventListener("click", this.onClick, true);
      window.addEventListener("phx:before-navigate", this.onBeforeNavigate);
    }

    this.handleEvent("autosave:clean", ({ id }) => {
      if (id === this.el.id && this.sent === this.edits) this.dirty = false;
    });

    this.handleEvent("unsaved:proceed", () => {
      const held = this.held;
      this.held = null;
      if (held?.step) {
        steppingTo = held.href;
        held.step();
      } else if (held?.link?.isConnected) {
        proceeding = true;
        try {
          held.link.click();
        } finally {
          proceeding = false;
        }
      }
    });
  },

  destroyed() {
    window.removeEventListener("beforeunload", this.onBeforeUnload);
    window.removeEventListener("phx:before-navigate", this.onBeforeNavigate);
    document.removeEventListener("click", this.onClick, true);
  },
};

// Takes a held history step again. The browser has already moved when
// `phx:before-navigate` fires, so with the Navigation API the entry it
// moved to is current and can be returned to even after a jump of several
// entries; without it the step is one back or one forward.
function heldStep(direction) {
  const key = window.navigation?.currentEntry?.key;
  if (key) return () => window.navigation.traverseTo(key);
  return direction === "forward" ? () => history.forward() : () => history.back();
}

// The LiveView link a click would follow away from `el`, or null: a click
// opening a new tab, or a link inside the editor itself, leaves nothing behind.
function leavingLink(event, el) {
  const link = event.target instanceof Element && event.target.closest("a[data-phx-link]");
  if (!link || el.contains(link)) return null;
  if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
    return null;
  }
  if (link.target && link.target !== "_self") return null;
  return link;
}
