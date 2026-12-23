/**
 * axe's label-content-name-mismatch (WCAG 2.5.3) as a helper: an element's
 * name must hold the text it shows, word for word and in order.
 */
const words = (text) =>
  text
    .normalize("NFKD")
    .split(/[^\p{L}\p{M}\p{N}]+/u)
    .filter(Boolean);

export function nameHoldsText(element) {
  const name = words(element.getAttribute("aria-label").toLowerCase());
  const shown = words(element.textContent.toLowerCase());
  return name.some((_, start) => shown.every((word, k) => name[start + k] === word));
}
