/**
 * LiveSocket accepts a single `dom.onBeforeElUpdated` callback, so passing a
 * second feature's callback there would silently replace the first. Bundles
 * keep a list instead and install the function this returns, which calls each
 * callback in turn with the same arguments.
 *
 * @param {Array<function(Element, Element): void>} callbacks
 * @returns {function(Element, Element): void}
 */
export function runEachBeforeElUpdated(callbacks) {
  return (fromEl, toEl) => {
    for (const callback of callbacks) callback(fromEl, toEl);
  };
}
