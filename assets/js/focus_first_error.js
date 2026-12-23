/**
 * Moves the focus to the first field a refused submit names, in reading
 * order, wherever on the booking page it is (`push_event(socket,
 * "focus-first-error", %{})`): the form's own fields, the location's phone
 * number, and a question asked beside the form.
 *
 * A field says it is refused with `aria-invalid="true"`; a question, whose
 * control may be a group of choices, with `data-invalid` on the element
 * around it, whose first control then takes the focus. The event is
 * dispatched after the patch, so the marks are already on the page.
 */

export const FOCUS_FIRST_ERROR_EVENT = "phx:focus-first-error"

const CONTROL = "input:not([type=hidden]), select, textarea, button"

export function focusFirstError() {
  const refused = document.querySelector('[aria-invalid="true"], [data-invalid]')
  if (!refused) return
  const control = refused.matches(CONTROL) ? refused : refused.querySelector(CONTROL)
  if (control) control.focus()
}

export function installFocusFirstError(root = window) {
  root.addEventListener(FOCUS_FIRST_ERROR_EVENT, focusFirstError)
  return () => root.removeEventListener(FOCUS_FIRST_ERROR_EVENT, focusFirstError)
}
