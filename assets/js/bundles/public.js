/**
 * Public Booking Bundle
 *
 * Loaded on public booking pages (/:username).
 */

import { initializeBundle } from "./bundle_utils"
import { AutoScrollToSlots } from "../utility_hooks"
import { PaymentRedirectOpenTab } from "../hooks/payment_redirect_open_tab"
import { BookingSuccess } from "../hooks/booking_success"
import { WeekGridScroll } from "../hooks/week_grid_scroll"
import { ClampedText } from "../hooks/clamped_text"
import { RhythmVideo, QuillVideo, BackgroundMotionToggle } from "../video_hooks"
import { installRevealIntoView } from "../reveal_into_view"
import { installFocusFirstError } from "../focus_first_error"

// `JS.dispatch("tymeslot:reveal", ...)` from a booking page's templates.
installRevealIntoView()

// `push_event(socket, "focus-first-error", ...)` after a refused submit.
installFocusFirstError()

// Define public-specific hooks
// (RecaptchaV3 is already registered in CoreHooks and inherited via initializeBundle)
const PublicHooks = {
  AutoScrollToSlots,
  PaymentRedirectOpenTab,
  // Hands a confirmed embedded booking to the host page (embed.js onSuccess/redirect).
  BookingSuccess,
  // The shared week grid's sideways scroll, on a narrow booking page.
  WeekGridScroll,
  // "Show more" on a meeting type's description, only when it is cut.
  ClampedText,
  RhythmVideo,
  QuillVideo,
  BackgroundMotionToggle
};

// Initialize bundle with shared utility (handles retry logic, errors, telemetry)
initializeBundle("public", PublicHooks).catch(error => {
  console.error("Public bundle initialization failed:", error);
});

export { AutoScrollToSlots };
