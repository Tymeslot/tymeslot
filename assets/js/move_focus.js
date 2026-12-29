/**
 * Moves the focus to an element by id, for when the server replaces the
 * control that held it (`push_event(socket, "focus", %{id: ...})`). Events are
 * dispatched after the patch, so the target is already on the page.
 *
 * `fallbacks` lists ids to try in turn when the element is gone, or is there
 * but cannot take the focus (a disabled button).
 */

export const MOVE_FOCUS_EVENT = "phx:focus"

export function moveFocus({ id, fallbacks = [] }) {
  for (const candidate of [id, ...fallbacks]) {
    const el = document.getElementById(candidate)
    if (!el) continue
    el.focus()
    if (document.activeElement === el) return
  }
}

export function installMoveFocus(root = window) {
  const listener = (event) => moveFocus(event.detail)
  root.addEventListener(MOVE_FOCUS_EVENT, listener)
  return () => root.removeEventListener(MOVE_FOCUS_EVENT, listener)
}
