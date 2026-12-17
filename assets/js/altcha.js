/**
 * The ALTCHA widget, built to `/assets/altcha.js` (esbuild profile `altcha`).
 *
 * Never part of a page bundle: `AltchaHook` (hooks/altcha_hook.js) inserts a
 * script tag for this file the first time a visitor touches a protected form,
 * so pages without one, and visitors who only browse, never download it.
 *
 * The vendored build is ALTCHA's "external" one (vendor/altcha/VERSION): its
 * styles ship separately (built to /assets/altcha.css, which the hook links
 * beside this script) and it bundles no Web Worker, so it never creates a
 * worker from a `blob:` URL. The proof-of-work worker is registered here from
 * a same-origin file, `altcha-argon2id-worker.js`, built beside this one, which
 * the CSP's `script-src 'self'` already allows. Its Argon2id is WebAssembly
 * compiled from bytes inside the file, so it fetches nothing further. Compiling
 * WebAssembly is what a policy without 'wasm-unsafe-eval' forbids, and the
 * pages' policy does not reach the worker: a worker loaded from a URL takes the
 * policy its own response carries, and static assets carry none.
 */

import '../vendor/altcha/altcha.js';

// The server issues Argon2id challenges (Tymeslot.Captcha.Altcha).
const ALGORITHMS = ['ARGON2ID'];

// The hook sets the worker's (digested) address from the page before it
// inserts this script; failing that, the worker sits beside this script.
const WORKER_FILE = 'altcha-argon2id-worker.js';

function workerAddress() {
  if (globalThis.$tymeslotAltchaWorker) return globalThis.$tymeslotAltchaWorker;
  if (document.currentScript && document.currentScript.src) {
    return new URL(WORKER_FILE, document.currentScript.src).href;
  }
  return `/assets/${WORKER_FILE}`;
}

const workerUrl = workerAddress();

ALGORITHMS.forEach((algorithm) => {
  globalThis.$altcha.algorithms.set(algorithm, () => new Worker(workerUrl));
});
