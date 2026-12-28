/**
 * Keep a typed secret in its input when LiveView patches the form around it.
 *
 * The server never sends a secret back, so it renders these inputs empty, and
 * a patch writes that empty value over every input without focus. An input
 * marked `data-typed-secret` has its current value copied into the incoming
 * patch instead, which leaves its errors, `aria-*` and disabled state under
 * server control. A per-input hook is insufficient because LiveView skips its
 * beforeUpdate callback when the markup is unchanged.
 *
 * To clear such an input, render it with a new id, as the SMTP form does on
 * submission and settings reload. No value is cached outside the DOM.
 *
 * @param {Element} fromEl the current element
 * @param {Element} toEl the incoming detached element
 * @returns {void}
 */
export function preserveTypedSecret(fromEl, toEl) {
  const selector = 'input[data-typed-secret]';

  if (fromEl.id && fromEl.id === toEl.id &&
      fromEl.matches(selector) && toEl.matches(selector)) {
    toEl.value = fromEl.value;
  }
}
