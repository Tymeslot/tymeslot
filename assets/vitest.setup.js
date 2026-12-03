// Runs before each test file.
//
// vitest.config.js turns isolation off, so the test files that one worker runs
// share a single jsdom window. Isolation would hand each file a fresh one;
// this file does that job instead. It records the pristine environment the
// first time a worker loads it, and after every test file puts back whatever
// that file changed: globals and prototypes, the document's own nodes,
// attributes and scroll, listeners on the window and document, pending timers,
// mutation observers, storage and the URL. A file therefore starts from the
// same environment whichever files ran before it in the same worker.
//
// What it cannot undo is a module mock: Vitest keeps `vi.mock` registrations
// for the later files in the worker, so a file that mocks a module unmocks it
// in its own afterAll (see calendar/render_grips.test.js).
import { afterAll, vi } from 'vitest'

const BASELINE = Symbol.for('tymeslot.vitest.baseline')

// Each file imports the code under test afresh, as under isolation, so
// module-level state (caches, counters, "already installed" flags) never
// carries over from an earlier file.
vi.resetModules()

const baseline = (globalThis[BASELINE] ??= recordBaseline())

afterAll(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.unstubAllEnvs()
  vi.restoreAllMocks()
  restoreEnvironment(baseline)
})

function recordBaseline() {
  const tracked = trackLeakableResources()
  const documentElement = document.documentElement

  return {
    tracked,
    href: location.href,
    // Every jsdom interface prototype (Element.prototype, HTMLElement.prototype,
    // Document.prototype and the rest), plus the singletons tests patch directly.
    descriptors: new Map(
      [
        globalThis,
        document,
        navigator,
        documentElement,
        document.head,
        document.body,
        ...interfacePrototypes(),
      ].map((target) => [target, ownDescriptors(target)]),
    ),
    values: globalValues(),
    attributes: new Map(
      [documentElement, document.head, document.body].map((el) => [el, attributesOf(el)]),
    ),
    children: [...documentElement.childNodes],
    head: document.head.innerHTML,
    body: document.body.innerHTML,
  }
}

// Wraps the APIs whose effects outlive a test file when it never cleans up:
// listeners on the window and document (hooks that were mounted but never
// destroyed, and modules that listen at import time), real timers that would
// fire during a later file, and mutation observers watching the shared
// document. Installed once per worker, before the baseline is recorded, so
// restoring the baseline keeps the wrappers in place.
function trackLeakableResources() {
  const tracked = {
    listeners: [],
    timeouts: new Set(),
    intervals: new Set(),
    frames: new Set(),
    observers: new Set(),
  }

  const persistent = (target) =>
    target === document ||
    target === document.documentElement ||
    target === document.head ||
    target === document.body

  const addEventListener = EventTarget.prototype.addEventListener
  EventTarget.prototype.addEventListener = function (type, listener, options) {
    if (persistent(this)) tracked.listeners.push([this, type, listener, options])
    return addEventListener.call(this, type, listener, options)
  }

  // Vitest binds the window's methods onto globalThis when it sets up jsdom,
  // so window.addEventListener never reaches the prototype patched above.
  const addWindowListener = window.addEventListener
  window.addEventListener = function (type, listener, options) {
    tracked.listeners.push([window, type, listener, options])
    return addWindowListener(type, listener, options)
  }

  wrapTimer('setTimeout', 'clearTimeout', tracked.timeouts)
  wrapTimer('setInterval', 'clearInterval', tracked.intervals)
  wrapTimer('requestAnimationFrame', 'cancelAnimationFrame', tracked.frames)

  const MutationObserver = window.MutationObserver
  window.MutationObserver = class extends MutationObserver {
    constructor(callback) {
      super(callback)
      tracked.observers.add(this)
    }
  }

  return tracked
}

function wrapTimer(set, clear, ids) {
  const setTimer = window[set]
  const clearTimer = window[clear]
  window[set] = function (...args) {
    const id = setTimer.apply(this, args)
    ids.add(id)
    return id
  }
  window[clear] = function (id) {
    ids.delete(id)
    return clearTimer.call(this, id)
  }
}

function restoreEnvironment(baseline) {
  const { tracked } = baseline

  for (const [target, type, listener, options] of tracked.listeners) {
    target.removeEventListener(type, listener, options)
  }
  tracked.listeners.length = 0
  for (const id of tracked.timeouts) clearTimeout(id)
  for (const id of tracked.intervals) clearInterval(id)
  for (const id of tracked.frames) cancelAnimationFrame(id)
  tracked.timeouts.clear()
  tracked.intervals.clear()
  tracked.frames.clear()
  for (const observer of tracked.observers) observer.disconnect()
  tracked.observers.clear()

  const documentElement = document.documentElement
  for (const node of [...documentElement.childNodes]) {
    if (!baseline.children.includes(node)) node.remove()
  }
  document.head.innerHTML = baseline.head
  document.body.innerHTML = baseline.body
  for (const [el, attributes] of baseline.attributes) {
    restoreAttributes(el, attributes)
    el.scrollTop = 0
    el.scrollLeft = 0
  }

  for (const [target, descriptors] of baseline.descriptors) {
    restoreDescriptors(target, descriptors)
  }
  restoreGlobalValues(baseline.values)

  localStorage.clear()
  sessionStorage.clear()
  if (location.href !== baseline.href) history.replaceState(null, '', baseline.href)
}

function interfacePrototypes() {
  const prototypes = Object.getOwnPropertyNames(globalThis)
    .filter((name) => /^[A-Z]/.test(name))
    .map((name) => globalThis[name]?.prototype)
    .filter((prototype) => prototype && typeof prototype === 'object')
  return new Set(prototypes)
}

function ownDescriptors(target) {
  const descriptors = new Map()
  for (const key of Object.getOwnPropertyNames(target)) {
    descriptors.set(key, Object.getOwnPropertyDescriptor(target, key))
  }
  return descriptors
}

// Vitest's environment exposes most window properties on globalThis as
// getter/setter pairs, so `window.matchMedia = fake` replaces the value
// behind an unchanged descriptor. These values are recorded separately.
function globalValues() {
  const values = new Map()
  for (const key of Object.getOwnPropertyNames(globalThis)) {
    const { get, set } = Object.getOwnPropertyDescriptor(globalThis, key)
    if (get && set) values.set(key, globalThis[key])
  }
  return values
}

// Vitest's own bookkeeping on globalThis, which it manages itself.
const ownedByVitest = (key) => /^__vi/i.test(key)

function restoreDescriptors(target, descriptors) {
  for (const key of Object.getOwnPropertyNames(target)) {
    if (ownedByVitest(key)) continue
    const original = descriptors.get(key)
    if (!original) {
      deleteOrFail(target, key)
    } else if (!sameDescriptor(Object.getOwnPropertyDescriptor(target, key), original)) {
      defineOrFail(target, key, original)
    }
  }
  for (const [key, original] of descriptors) {
    if (!Object.prototype.hasOwnProperty.call(target, key)) defineOrFail(target, key, original)
  }
}

function restoreGlobalValues(values) {
  for (const [key, value] of values) {
    if (!Object.is(globalThis[key], value)) globalThis[key] = value
  }
}

function sameDescriptor(a, b) {
  return (
    Object.is(a.value, b.value) &&
    a.get === b.get &&
    a.set === b.set &&
    a.writable === b.writable &&
    a.enumerable === b.enumerable &&
    a.configurable === b.configurable
  )
}

// A property a test made non-configurable cannot be put back, and would leak
// into every later file in the worker; fail the file that did it instead.
function deleteOrFail(target, key) {
  if (!Reflect.deleteProperty(target, key)) {
    throw new Error(`vitest.setup.js: cannot remove ${String(key)}, which this file added to ${nameOf(target)} as non-configurable`)
  }
}

function defineOrFail(target, key, descriptor) {
  if (!Reflect.defineProperty(target, key, descriptor)) {
    throw new Error(`vitest.setup.js: cannot restore ${String(key)} on ${nameOf(target)}, which this file made non-configurable`)
  }
}

function nameOf(target) {
  if (target === globalThis) return 'window'
  return target.constructor?.name ?? String(target)
}

function attributesOf(el) {
  return [...el.attributes].map(({ name, value }) => [name, value])
}

function restoreAttributes(el, attributes) {
  for (const { name } of [...el.attributes]) el.removeAttribute(name)
  for (const [name, value] of attributes) el.setAttribute(name, value)
}
