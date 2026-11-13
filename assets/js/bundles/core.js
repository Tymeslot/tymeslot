/**
 * Core Bundle - Shared across all routes
 *
 * This bundle contains the essential LiveView infrastructure
 * and utilities used across all pages. Always loaded.
 */

import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../../vendor/topbar.cjs"

// Core utility hooks used everywhere
import { initializeBundle } from "./bundle_utils"
import { PageReload, VideoHoverPreview, ModalFocusTrap, SidebarEscape } from "../ui_interaction_hooks"
import { Flash, ConnectionStatus, AutoFocus, ScrollReset, CopyOnClick, scrollPageToTop, shouldScrollToTopOnNavigate } from "../utility_hooks"
import { ClipboardCopy } from "../clipboard_hook"
import { RecaptchaV3Hook } from "../hooks/recaptcha_v3_hook"
import { AltchaHook } from "../hooks/altcha_hook"
import { EmailLogoUpload } from "../hooks/email_logo_upload"
import { CustomColourPicker } from "../hooks/custom_colour_picker"
import { AutoUpload } from "../hooks/auto_upload"
import { ScrollStrip } from "../hooks/scroll_strip"
import { Select } from "../hooks/select"
import { DateTimePicker } from "../hooks/date_time_picker"
import { StageScale, prefitStages } from "../hooks/stage_scale"
import { StickyNavClearance } from "../hooks/sticky_nav_clearance"
import { ShareLink, StageIframe } from "../hooks/share_link"
import { installAnalytics, installEventBridge, installClickTracking, AnalyticsView } from "../analytics"
import { installImageFallback } from "../image_fallback"
import { installClipboardCopy } from "../clipboard_copy"
import { installTooltips } from "../tooltip"
import { liveSocketPath } from "../live_socket_path"
import { takeAttendeePrefill } from "../attendee_prefill"
import { isPhone } from "../calendar/viewport.js"

// Reveal image fallbacks on load error (replaces inline onerror handlers).
installImageFallback()

// Copy [data-clipboard-text] elements on click (replaces inline clipboard handlers).
installClipboardCopy()
installTooltips()

// CSRF token
let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

// Detect user timezone
function getUserTimezone() {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "Europe/Tallinn"
  } catch (e) {
    return "Europe/Tallinn"
  }
}

// Core hooks available on all pages
const CoreHooks = {
  // UI interactions
  PageReload,
  VideoHoverPreview,
  ModalFocusTrap,
  SidebarEscape,

  // Utilities
  Flash,
  ConnectionStatus,
  AutoFocus,
  ScrollReset,
  CopyOnClick,
  ClipboardCopy,

  // Spam protection — mounts only on forms that carry the RecaptchaV3 hook
  // (auth signup, public booking, contact forms), so registering it globally is
  // free on pages without such a form.
  RecaptchaV3: RecaptchaV3Hook,
  // ALTCHA: on the wrapper around the widget, loading it on first use
  Altcha: AltchaHook,

  // Analytics (view-on-mount beacon; click tracking is delegated, not a hook)
  AnalyticsView,

  // Self-hosted admin email-branding logo picker. It lives in core because
  // /admin has no route bundle of its own, and pulling in the dashboard
  // bundle for one hook would cost far more than the hook does. It mounts
  // only on the element carrying phx-hook, so every other page ignores it.
  EmailLogoUpload,

  // The admin email accent uses the theme customiser's colour picker, and
  // /admin has no route bundle (see EmailLogoUpload above).
  CustomColourPicker,

  // Onboarding's profile step mounts this for the avatar picker, and
  // onboarding runs its own live_session with no route bundle (see
  // RouteBundleHook), so the dashboard bundle's lazy-loaded copy never
  // reaches it. Registered here for the same reason as EmailLogoUpload
  // above; the dashboard bundle still overrides this with its lazy-loaded
  // version for dashboard pages.
  AutoUpload,

  // Every tab strip and segmented control carries it, and those render on
  // pages without the dashboard bundle (the analytics page), so it
  // is registered for every page. It is a few lines.
  ScrollStrip,

  // `<.select>`, on every kind of page: the dashboard, onboarding, booking
  // pages, and the marketing contact form.
  Select,
  DateTimePicker,

  // The onboarding stage's page miniature and its sticky nav row; onboarding
  // has no route bundle (see AutoUpload above), so they are registered here.
  // Each is a few lines. So are the live step's share button and the
  // iframe of the host's real page it switches on.
  StageScale,
  StickyNavClearance,
  ShareLink,
  StageIframe
}

// The onboarding stage's miniature is sized by a hook, which only mounts once
// the socket connects; fitting it now keeps a reload from showing it small
// and then growing (stage_scale.js).
prefitStages()

// /embed-live for framed pages and pages served as an embed (see liveSocketPath)
const socketPath = liveSocketPath()

// Initialize LiveSocket with core hooks
// Route-specific bundles will extend this with additional hooks before connecting
// A booking link's `#name=…&email=…` fragment, read before the socket
// connects. Only booking pages take it (attendee_prefill.js), so a fragment on
// any other page is left alone.
const attendeePrefill = document.documentElement.classList.contains("scheduling-app")
  ? takeAttendeePrefill()
  : {}

let liveSocket = new LiveSocket(socketPath, Socket, {
  params: {
    _csrf_token: csrfToken,
    timezone: getUserTimezone(),
    attendee_prefill: attendeePrefill,
    // The calendar picks its view by width before its hook has mounted
    // (TymeslotWeb.Dashboard.Calendar.Viewport).
    viewport: isPhone() ? "phone" : "wide"
  },
  hooks: CoreHooks
})

// Progress bar
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// Scroll to top on forward live navigation (e.g. clicking an internal
// `navigate` link, including a link to the page you're already on). The guard
// keeps patch navigations and back/forward at their existing scroll position.
window.addEventListener("phx:navigate", ({ detail }) => {
  if (shouldScrollToTopOnNavigate(detail)) scrollPageToTop()
})

// Global event handlers
window.addEventListener("phx:reset-form", (e) => {
  const form = document.getElementById(e.detail.id);
  if (form) form.reset();
});

// Move focus to an element by id, for when the server replaces the control
// that held it (`push_event(socket, "focus", %{id: ...})`). Events dispatch
// after the patch, so the target is already in the DOM.
window.addEventListener("phx:focus", (e) => {
  const el = document.getElementById(e.detail.id);
  if (el) el.focus();
});

// Bring the first error inside a container into view after a rejected
// submit (`push_event(socket, "scroll-to-error", %{id: ...})`): a field error
// or an alert box below the fold of a scrolling dialog body is otherwise
// never seen on a phone. Scrolls only; focusing the field would open the
// on-screen keyboard and shrink the view again.
window.addEventListener("phx:scroll-to-error", (e) => {
  const container = document.getElementById(e.detail.id);
  const target = container && container.querySelector('[role="alert"], [aria-invalid="true"]');
  if (target) target.scrollIntoView({ block: "center", inline: "nearest" });
});

// Inline "Saved" pulse for the admin settings autosave inputs. The flash
// toast still fires top-right, but when the trigger is blur (the user has
// already moved their focus away from the input), an adjacent visual
// confirmation reads much faster than the toast.
window.addEventListener("phx:ts:setting-saved", (e) => {
  const id = `setting-input-${e.detail.key}`;
  const el = document.getElementById(id);
  if (!el) return;

  const pulseClasses = ["ring-4", "ring-turquoise-400", "border-turquoise-500"];
  el.classList.add(...pulseClasses);
  clearTimeout(el.__tymeslot_savedPulseTimer);
  el.__tymeslot_savedPulseTimer = setTimeout(() => {
    el.classList.remove(...pulseClasses);
  }, 1200);
});

// "Use default" on an admin choice row removes itself once the override is
// cleared. Keyboard focus moves to the option now chosen instead of being
// dropped on the page.
window.addEventListener("phx:ts:focus-chosen", (e) => {
  const group = document.getElementById(e.detail.id);
  const chosen = group && group.querySelector('[aria-pressed="true"]');
  if (chosen) chosen.focus();
});

window.addEventListener("phx:copy-to-clipboard", (e) => {
  const text = e.detail.text;
  if (navigator.clipboard) {
    navigator.clipboard.writeText(text).then(() => {
      console.log('Copied to clipboard');
    }).catch(err => {
      console.error('Failed to copy:', err);
    });
  }
});

window.addEventListener("tymeslot:clip-copy", (e) => {
  const message = e.detail.message || "Copied to clipboard!";
  const kind = e.detail.kind || "info";

  const container = document.getElementById("flash-group") || document.body;
  const toast = document.createElement("div");

  const isError = kind === "error" || message.toLowerCase().includes("fail") || message.toLowerCase().includes("unavailable");

  toast.className = `fixed top-4 right-4 z-[10060] w-80 sm:w-96 rounded-2xl p-5 shadow-2xl border-2 transition-all duration-500 transform translate-y-4 opacity-0 scale-95 cursor-pointer ${
    isError
      ? "bg-red-50 border-red-100 text-red-900 shadow-red-500/10"
      : "bg-white border-turquoise-100 text-slate-900 shadow-turquoise-500/10"
  }`;

  toast.innerHTML = `
    <div class="relative z-10 flex items-start gap-4">
      <div class="shrink-0 w-10 h-10 rounded-xl flex items-center justify-center shadow-sm border ${
        isError ? "bg-white border-red-100 text-red-500" : "bg-turquoise-50 border-turquoise-100 text-turquoise-600"
      }">
        <svg class="h-6 w-6" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2.5" d="${
            isError
              ? "M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-2.5L13.732 4c-.77-.833-1.964-.833-2.732 0L3.732 16.5c-.77.833.192 2.5 1.732 2.5z"
              : "M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
          }" />
        </svg>
      </div>
      <div class="flex-1 min-w-0">
        <p class="text-sm font-bold leading-relaxed">${message}</p>
      </div>
    </div>
  `;

  container.appendChild(toast);

  setTimeout(() => {
    toast.classList.remove("translate-y-4", "opacity-0", "scale-95");
    toast.classList.add("translate-y-0", "opacity-100", "scale-100");
  }, 20);

  const removeToast = () => {
    toast.classList.add("opacity-0", "translate-y-4", "scale-95");
    toast.classList.remove("opacity-100", "translate-y-0", "scale-100");
    setTimeout(() => toast.remove(), 500);
  };

  toast.addEventListener("click", removeToast);
  setTimeout(removeToast, 5000);
});

// Loading state for plain (non-LiveView) form submits that navigate away —
// e.g. the Stripe Connect onboarding POST, which makes two Stripe API calls
// before redirecting, so the page can sit for a second or two. Opt in with
// `data-submit-loading` on the <form>; the button reveals `[data-submit-spinner]`
// and hides `[data-submit-label]`, then disables so it can't be rage-clicked.
document.addEventListener("submit", (e) => {
  const form = e.target;
  if (!form || !form.matches || !form.matches("form[data-submit-loading]")) return;

  const spinner = form.querySelector("[data-submit-spinner]");
  if (spinner) spinner.classList.replace("hidden", "inline-flex");

  const label = form.querySelector("[data-submit-label]");
  if (label) label.classList.add("hidden");

  // Defer disabling: a button disabled synchronously inside its own submit
  // handler can cancel the submission in some browsers. A 0ms timeout lets the
  // navigation start first, then locks the button against further clicks.
  const button = form.querySelector("button[type=submit]");
  if (button) setTimeout(() => { button.disabled = true; }, 0);
}, true);

// OAuth disconnect suppression
document.addEventListener("click", (e) => {
  const link = e.target && e.target.closest
    ? e.target.closest("a[data-tymeslot-suppress-lv-disconnect]")
    : null;

  if (!link) return;
  window.__tymeslot_suppress_lv_disconnect_until = Date.now() + 2500;
}, true);

// Vendor-neutral analytics: facade (buffers until a provider arrives, and is a
// bounded no-op when none ever does) plus the bridge that forwards
// server-pushed `ts:analytics` events to it.
installAnalytics();
installEventBridge();
installClickTracking();

// Export for route bundles to extend. `window.Tymeslot` publishes the shared
// bundle runtime so any downstream bundle — including one built and served from
// a separate source tree — can connect via the same window handshake without a
// compile-time import. Core has no knowledge of who consumes it.
window.liveSocket = liveSocket;
window.CoreHooks = CoreHooks;
window.Tymeslot = { initializeBundle };

export { liveSocket, CoreHooks, getUserTimezone };
