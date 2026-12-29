/**
 * Behavioral tests for the Tymeslot embedding widget (embed.js).
 *
 * Tests focus on observable behavior — DOM changes, API surface, and security
 * properties — rather than implementation details like variable names.
 */

import { beforeAll, beforeEach, afterEach, describe, expect, test, vi } from 'vitest'
import { readFileSync } from 'fs'
import { resolve, dirname } from 'path'
import { fileURLToPath } from 'url'

const __dirname = dirname(fileURLToPath(import.meta.url))

function loadEmbedScript() {
  const src = readFileSync(
    resolve(__dirname, '../embed.js'),
    'utf-8'
  )
  // eslint-disable-next-line no-eval
  eval(src)
}

// Load and execute embed.js once. The IIFE sets window.TymeslotBooking.
beforeAll(loadEmbedScript)

beforeEach(() => {
  document.body.innerHTML = ''
  document.body.style.overflow = ''
  document.body.style.removeProperty('overflow')
  document.documentElement.removeAttribute('data-embedded')
})

afterEach(() => {
  // embed.js holds the page's pre-modal overflow at module scope and releases
  // it only when a close() runs to completion. Ripping the node out below would
  // strand that lock, so a test that leaves a modal open carries it into the
  // next test. Drive a real close on fake timers to release it deterministically.
  if (document.getElementById('tymeslot-modal')) {
    vi.useFakeTimers()
    window.TymeslotBooking.close()
    vi.runAllTimers()
  }
  vi.useRealTimers()

  // Clean up any modals or floating buttons left over by tests
  document.getElementById('tymeslot-modal')?.remove()
  document.getElementById('tymeslot-floating-button')?.remove()
})

describe('Public API', () => {
  test('exposes TymeslotBooking on window with all required methods', () => {
    expect(window.TymeslotBooking).toBeDefined()
    expect(typeof window.TymeslotBooking.open).toBe('function')
    expect(typeof window.TymeslotBooking.close).toBe('function')
    expect(typeof window.TymeslotBooking.initFloating).toBe('function')
    expect(typeof window.TymeslotBooking.embed).toBe('function')
    expect(typeof window.TymeslotBooking.showError).toBe('function')
  })
})

describe('open()', () => {
  test('adds a modal overlay to the document body', () => {
    window.TymeslotBooking.open('alice')

    expect(document.getElementById('tymeslot-modal')).not.toBeNull()
  })

  test('embeds a booking iframe inside the modal', () => {
    window.TymeslotBooking.open('alice')

    const iframe = document.querySelector('#tymeslot-modal iframe')
    expect(iframe).not.toBeNull()
    expect(iframe.src).toContain('alice')
  })

  test('URL-encodes the username in the iframe src', () => {
    // A username that would be dangerous if not encoded
    window.TymeslotBooking.open('user name')

    const iframe = document.querySelector('#tymeslot-modal iframe')
    expect(iframe.src).toContain('user%20name')
    expect(iframe.src).not.toContain('user name')
  })

  test('blocks body scrolling while modal is open', () => {
    window.TymeslotBooking.open('alice')

    expect(document.body.style.overflow).toBe('hidden')
  })

  test('replaces an existing modal rather than stacking a second one', async () => {
    // close() uses a 300ms animation delay before removing the DOM element,
    // so we need fake timers to advance past it.
    vi.useFakeTimers()

    window.TymeslotBooking.open('alice')
    window.TymeslotBooking.open('bob')

    // Advance past the 300ms removal animation
    await vi.runAllTimersAsync()

    const modals = document.querySelectorAll('#tymeslot-modal')
    expect(modals.length).toBe(1)
  })
})

describe('modal sizing', () => {
  test('uses legacy default max-width of 640px when no layout is set', () => {
    // Back-compat: a popup snippet that predates the column layout carries no
    // layout, so it must keep the original 640px modal default rather than
    // silently widening to 1000px on upgrade.
    window.TymeslotBooking.open('alice')

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    expect(container.style.maxWidth).toContain('640px')
  })

  test('uses 1000px default max-width when layout=column', () => {
    window.TymeslotBooking.open('alice', { layout: 'column' })

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    expect(container.style.maxWidth).toContain('1000px')
  })

  test('honours options.maxWidth when explicitly passed', () => {
    window.TymeslotBooking.open('alice', { maxWidth: 1200 })

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    expect(container.style.maxWidth).toContain('1200px')
  })

  test('inherits data-max-width from a sibling inline container when none is passed', () => {
    const inline = document.createElement('div')
    inline.id = 'tymeslot-booking'
    inline.setAttribute('data-username', 'alice')
    inline.setAttribute('data-max-width', '900')
    document.body.appendChild(inline)

    window.TymeslotBooking.open('alice')

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    expect(container.style.maxWidth).toContain('900px')
  })

  test('caps modal max-height with 100px headroom from the viewport', () => {
    window.TymeslotBooking.open('alice')

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    expect(container.style.maxHeight).toContain('calc(100vh - 100px)')
  })

  test('the placeholder is never taller than a short window allows the popup to be', () => {
    const original = window.innerHeight
    window.innerHeight = 500

    try {
      window.TymeslotBooking.open('alice')
      const frame = document.querySelector('#tymeslot-modal [data-tymeslot-frame]')
      expect(frame.style.height).toBe('400px')
    } finally {
      window.innerHeight = original
    }
  })

  test('the overlay counts its padding inside the window, so the dialog stays centred within it', () => {
    // A full-window overlay with content-box padding is 40px wider than the
    // window: the column popup on an 810px tablet then ran past its right edge.
    window.TymeslotBooking.open('alice', { layout: 'column' })

    const modal = document.getElementById('tymeslot-modal')
    expect(modal.style.width).toBe('100%')
    expect(modal.style.padding).toBe('20px')
    expect(modal.style.boxSizing).toBe('border-box')
  })

  test('the iframe is a block, so the clipping frame has no line-box gap to scroll', () => {
    window.TymeslotBooking.open('alice')

    const iframe = document.querySelector('#tymeslot-modal [data-tymeslot-frame] iframe')
    expect(iframe.style.display).toBe('block')
  })

  test('mobile full-screen stylesheet is injected once', () => {
    window.TymeslotBooking.open('alice')
    const first = document.getElementById('tymeslot-modal-styles')
    expect(first).not.toBeNull()
    expect(first.textContent).toContain('@media (max-width: 768px)')

    // Opening a second modal must not duplicate the stylesheet
    window.TymeslotBooking.close()
    window.TymeslotBooking.open('bob')
    expect(document.querySelectorAll('#tymeslot-modal-styles').length).toBe(1)
  })
})

describe('close()', () => {
  test('removes the modal from the DOM after the animation delay', async () => {
    vi.useFakeTimers()

    window.TymeslotBooking.open('alice')
    expect(document.getElementById('tymeslot-modal')).not.toBeNull()

    window.TymeslotBooking.close()
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).toBeNull()
  })

  test('restores body overflow to what it was before the modal opened', async () => {
    vi.useFakeTimers()

    document.body.style.overflow = 'scroll'
    window.TymeslotBooking.open('alice')
    expect(document.body.style.overflow).toBe('hidden')

    window.TymeslotBooking.close()
    await vi.runAllTimersAsync()

    expect(document.body.style.overflow).toBe('scroll')
  })

  test('restores page scroll after the popup is reopened', async () => {
    vi.useFakeTimers()

    document.body.style.overflow = 'scroll'
    window.TymeslotBooking.open('alice')
    // Reopening (a second Book button, or the same one twice) used to capture
    // the locked 'hidden' as the page's own value, so closing restored 'hidden'
    // and left the embedder's page permanently unscrollable.
    window.TymeslotBooking.open('bob')
    await vi.runAllTimersAsync()

    window.TymeslotBooking.close()
    await vi.runAllTimersAsync()

    expect(document.body.style.overflow).toBe('scroll')
  })

  test('keeps page scroll locked while a reopened modal is still open', async () => {
    vi.useFakeTimers()

    document.body.style.overflow = 'scroll'
    window.TymeslotBooking.open('alice')
    window.TymeslotBooking.open('bob')
    // The superseded modal's deferred teardown must not fire and hand scrolling
    // back to the page while the replacement modal is on screen.
    await vi.runAllTimersAsync()

    expect(document.body.style.overflow).toBe('hidden')
  })

  test('leaves only one modal in the DOM when reopened', () => {
    vi.useFakeTimers()

    window.TymeslotBooking.open('alice')
    window.TymeslotBooking.open('bob')

    expect(document.querySelectorAll('#tymeslot-modal').length).toBe(1)
  })

  test('releases the page scroll when a reopen is rejected for a missing username', async () => {
    vi.useFakeTimers()

    document.body.style.overflow = 'scroll'
    window.TymeslotBooking.open('alice')
    // The existing modal is torn down before the username is validated, so the
    // rejected call still owns the scroll lock and has to hand it back.
    window.TymeslotBooking.open('')
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).toBeNull()
    expect(document.body.style.overflow).toBe('scroll')
  })

  test('does nothing and does not throw when no modal is open', () => {
    expect(() => window.TymeslotBooking.close()).not.toThrow()
  })
})

describe('initFloating()', () => {
  test('adds a floating button to the document body', () => {
    window.TymeslotBooking.initFloating('alice')

    expect(document.getElementById('tymeslot-floating-button')).not.toBeNull()
  })

  test('replaces an existing floating button instead of adding a second', () => {
    window.TymeslotBooking.initFloating('alice')
    window.TymeslotBooking.initFloating('bob')

    const buttons = document.querySelectorAll('#tymeslot-floating-button')
    expect(buttons.length).toBe(1)
  })
})

describe('embed()', () => {
  test('embeds a booking iframe inside the target container', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'alice')

    const iframe = container.querySelector('iframe')
    expect(iframe).not.toBeNull()
    expect(iframe.src).toContain('alice')
  })

  test('URL-encodes each segment of the address in the embedded iframe src', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'user name/page?x')

    const iframe = container.querySelector('iframe')
    expect(new URL(iframe.src).pathname).toBe('/user%20name/page%3Fx')
  })

  // A booking page's address is `<username>/<page>`: the slash between the
  // two stays a path separator, or the page would be a username of its own.
  test('keeps the slash of a booking page address', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'joern/coaching')

    const iframe = container.querySelector('iframe')
    expect(new URL(iframe.src).pathname).toBe('/joern/coaching')
  })

  test('logs an error when the selector matches no element', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {})

    window.TymeslotBooking.embed('#does-not-exist', 'alice')

    expect(spy).toHaveBeenCalledWith(
      expect.stringContaining('Tymeslot'),
      expect.stringContaining('#does-not-exist')
    )
    spy.mockRestore()
  })
})

describe('embed() options and container attributes', () => {
  const addContainer = (id, attributes = {}) => {
    const container = document.createElement('div')
    container.id = id
    Object.entries(attributes).forEach(([name, value]) => container.setAttribute(name, value))
    document.body.appendChild(container)
    return container
  }

  const frameUrl = (container) => new URL(container.querySelector('iframe').src)

  test('one options object shared by two calls carries nothing from the first container', () => {
    addContainer('first', {
      'data-meeting-type': 'intro-call',
      'data-max-width': '500',
      'data-min-height': '700',
      'data-prefill-name': 'Ada',
      'data-prefill-email': 'ada@example.com'
    })
    const second = addContainer('second')
    const shared = { theme: '2' }

    window.TymeslotBooking.embed('#first', 'alice', shared)
    window.TymeslotBooking.embed('#second', 'alice', shared)

    expect(shared).toEqual({ theme: '2' })
    expect(frameUrl(second).pathname).toBe('/alice')
    expect(frameUrl(second).hash).toBe('')
    expect(second.firstElementChild.style.maxWidth).toBe('640px')
    expect(second.firstElementChild.style.height).toBe('600px')
    expect(second.firstElementChild.style.minHeight).toBe('')
  })

  test('reads theme, colour, language and layout from the container', () => {
    const container = addContainer('styled', {
      'data-theme': '2',
      'data-primary-color': '#ff0000',
      'data-locale': 'de',
      'data-layout': 'column'
    })

    window.TymeslotBooking.embed('#styled', 'alice')

    const params = frameUrl(container).searchParams
    expect(params.get('theme')).toBe('2')
    expect(params.get('primary-color')).toBe('#ff0000')
    expect(params.get('locale')).toBe('de')
    expect(params.get('layout')).toBe('column')
    expect(container.firstElementChild.style.maxWidth).toBe('1000px')
  })

  test('an explicit option wins over the attribute, and an empty one does not', () => {
    const container = addContainer('both', {
      'data-theme': '2',
      'data-locale': 'de',
      'data-layout': 'column',
      'data-meeting-type': 'intro-call',
      'data-max-width': '500',
      'data-prefill-name': 'Ada'
    })

    window.TymeslotBooking.embed('#both', 'alice', {
      theme: '1',
      locale: undefined,
      layout: 'default',
      meetingType: 'deep-dive',
      maxWidth: 800,
      prefill: { name: 'Grace' }
    })

    const url = frameUrl(container)
    expect(url.pathname).toBe('/alice/deep-dive')
    expect(url.searchParams.get('theme')).toBe('1')
    expect(url.searchParams.get('locale')).toBe('de')
    expect(url.searchParams.get('layout')).toBe('default')
    expect(url.hash).toBe('#name=Grace')
    expect(container.firstElementChild.style.maxWidth).toBe('800px')
  })
})

describe('postMessage resize handler', () => {
  test('applies height from resize messages originating from the expected domain', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'alice')

    const iframe = document.querySelector('iframe[title="Booking Widget"]')
    expect(iframe).not.toBeNull()

    const wrapper = iframe.parentNode
    wrapper.dataset.constrained = 'true'
    wrapper.dataset.constraintHeight = '800'

    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 500 }
      })
    )

    expect(wrapper.style.height).toBe('500px')
  })

  test('caps height in constrained mode', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'alice')

    const iframe = document.querySelector('iframe[title="Booking Widget"]')
    expect(iframe).not.toBeNull()

    const wrapper = iframe.parentNode
    wrapper.dataset.constrained = 'true'
    wrapper.dataset.constraintHeight = '400'

    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 600 }
      })
    )

    expect(wrapper.style.height).toBe('400px')
  })

  test('unconstrained inline embed applies posted height verbatim — grows', () => {
    const container = document.createElement('div')
    container.id = 'grow-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#grow-test', 'alice')

    const iframe = document.querySelector('#grow-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 800 }
      })
    )

    expect(wrapper.style.height).toBe('800px')
  })

  test('unconstrained inline embed applies posted height verbatim — shrinks below initial', () => {
    const container = document.createElement('div')
    container.id = 'shrink-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#shrink-test', 'alice')

    const iframe = document.querySelector('#shrink-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // Initial placeholder is 600px — shrink to 250 to verify no persistent floor
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 250 }
      })
    )

    expect(wrapper.style.height).toBe('250px')
    expect(parseInt(wrapper.style.minHeight || '0', 10)).toBe(0)
  })

  test('ignores non-finite height values', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'alice')

    const iframe = document.querySelector('iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode
    wrapper.dataset.constrained = 'true'
    wrapper.dataset.constraintHeight = '800'

    // Set a known starting height via constrained resize
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 500 }
      })
    )
    expect(wrapper.style.height).toBe('500px')

    // NaN should be ignored
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: NaN }
      })
    )
    expect(wrapper.style.height).toBe('500px')

    // Negative should be ignored
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: -100 }
      })
    )
    expect(wrapper.style.height).toBe('500px')
  })

  test('constrained wrapper caps applied height at constraintHeight', () => {
    const container = document.createElement('div')
    container.id = 'constrained-cap-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#constrained-cap-test', 'alice')

    const iframe = document.querySelector('#constrained-cap-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    wrapper.dataset.constrained = 'true'
    wrapper.dataset.constraintHeight = '250'

    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 600 }
      })
    )

    expect(wrapper.style.height).toBe('250px')
  })

  test('reserves 600px before the first resize message when the embedder names no height', () => {
    const container = document.createElement('div')
    container.id = 'default-height-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#default-height-test', 'alice')

    const iframe = document.querySelector('#default-height-test iframe[title="Booking Widget"]')
    expect(iframe.parentNode.style.height).toBe('600px')
  })

  test('data-initial-height sets the placeholder height shown before first resize message', () => {
    const container = document.createElement('div')
    container.id = 'initial-height-test'
    container.setAttribute('data-initial-height', '500')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#initial-height-test', 'alice')

    const iframe = document.querySelector('#initial-height-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.height).toBe('500px')
  })

  test('data-min-height is accepted as a legacy alias for data-initial-height', () => {
    const container = document.createElement('div')
    container.id = 'legacy-min-height-test'
    container.setAttribute('data-min-height', '550')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#legacy-min-height-test', 'alice')

    const iframe = document.querySelector('#legacy-min-height-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.height).toBe('550px')
  })

  test('initial height is replaced by resize message — no persistent floor', () => {
    const container = document.createElement('div')
    container.id = 'no-persistent-floor-test'
    container.setAttribute('data-initial-height', '600')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#no-persistent-floor-test', 'alice')

    const iframe = document.querySelector('#no-persistent-floor-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // Sanity-check the initial placeholder
    expect(wrapper.style.height).toBe('600px')

    // Posted height of 350 must be applied verbatim — no floor at 600
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 350 }
      })
    )

    expect(wrapper.style.height).toBe('350px')
  })

  test('initial height below 200 is clamped to 200', () => {
    const container = document.createElement('div')
    container.id = 'clamp-initial-test'
    container.setAttribute('data-initial-height', '100')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#clamp-initial-test', 'alice')

    const iframe = document.querySelector('#clamp-initial-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.height).toBe('200px')
  })

  test('data-initial-height above 2000 is clamped to 2000', () => {
    const container = document.createElement('div')
    container.id = 'initial-height-upper-clamp-test'
    container.setAttribute('data-initial-height', '99999')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#initial-height-upper-clamp-test', 'alice')

    const iframe = document.querySelector('#initial-height-upper-clamp-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.height).toBe('2000px')
  })

  test('applies legacy default maxWidth of 640px and centering margins when no layout set', () => {
    // Back-compat: an inline snippet predating the column layout carries no
    // data-layout, so it keeps the original 640px default — not the wider
    // 1000px column default.
    const container = document.createElement('div')
    container.id = 'max-width-default-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-width-default-test', 'alice')

    const iframe = document.querySelector('#max-width-default-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('640px')
    expect(wrapper.style.marginLeft).toBe('auto')
    expect(wrapper.style.marginRight).toBe('auto')
  })

  test('applies 1000px default maxWidth when layout=column and no max-width attribute', () => {
    const container = document.createElement('div')
    container.id = 'max-width-column-default-test'
    container.setAttribute('data-layout', 'column')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-width-column-default-test', 'alice', { layout: 'column' })

    const iframe = document.querySelector(
      '#max-width-column-default-test iframe[title="Booking Widget"]'
    )
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('1000px')
  })

  test('respects custom data-max-width attribute', () => {
    const container = document.createElement('div')
    container.id = 'max-width-custom-test'
    container.setAttribute('data-max-width', '900')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-width-custom-test', 'alice')

    const iframe = document.querySelector('#max-width-custom-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('900px')
  })

  test('data-max-width below 200 is clamped to 200', () => {
    const container = document.createElement('div')
    container.id = 'max-width-clamp-test'
    container.setAttribute('data-max-width', '100')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-width-clamp-test', 'alice')

    const iframe = document.querySelector('#max-width-clamp-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('200px')
  })

  test('data-max-width above 2000 is clamped to 2000', () => {
    const container = document.createElement('div')
    container.id = 'max-width-upper-clamp-test'
    container.setAttribute('data-max-width', '5000')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-width-upper-clamp-test', 'alice')

    const iframe = document.querySelector('#max-width-upper-clamp-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('2000px')
  })

  test('does not throw when e.data is null', () => {
    // A postMessage from the expected origin with null data should be silently ignored.
    expect(() => {
      window.dispatchEvent(
        new MessageEvent('message', {
          origin: window.location.origin,
          data: null
        })
      )
    }).not.toThrow()
  })

  test('does not throw when e.data is a primitive', () => {
    expect(() => {
      window.dispatchEvent(
        new MessageEvent('message', {
          origin: window.location.origin,
          data: 'plain string'
        })
      )
    }).not.toThrow()
  })

  test('ignores resize messages that originate from a different domain', () => {
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#booking-container', 'alice')

    const iframe = document.querySelector('iframe[title="Booking Widget"]')
    expect(iframe).not.toBeNull()

    const wrapper = iframe.parentNode
    wrapper.dataset.constrained = 'true'
    wrapper.dataset.constraintHeight = '800'

    // First establish a known height via a legitimate constrained message so the
    // evil-origin assertion has a meaningful value to compare against.
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 500 }
      })
    )
    expect(wrapper.style.height).toBe('500px')

    // A message from an attacker-controlled domain must not change the height
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: 'https://evil.example.com',
        data: { type: 'tymeslot-resize', height: 9999 }
      })
    )
    expect(wrapper.style.height).toBe('500px')
  })
})

describe('layout back-compat (no data-layout = legacy default)', () => {
  test('no data-layout keeps the legacy 640px max-width default', () => {
    const container = document.createElement('div')
    container.id = 'legacy-no-layout-width'
    document.body.appendChild(container)

    // No layout option at all — simulates a snippet deployed before column.
    window.TymeslotBooking.embed('#legacy-no-layout-width', 'alice')

    const iframe = document.querySelector('#legacy-no-layout-width iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('640px')
  })

  test('no data-layout treats data-min-height as a persistent floor — does not shrink below it', () => {
    const container = document.createElement('div')
    container.id = 'legacy-floor-test'
    container.setAttribute('data-min-height', '500')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#legacy-floor-test', 'alice')

    const iframe = document.querySelector('#legacy-floor-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // Initial placeholder reflects the min-height
    expect(wrapper.style.height).toBe('500px')

    // A posted height below the floor must be clamped UP to the floor
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 300 }
      })
    )
    expect(wrapper.style.height).toBe('500px')

    // A posted height above the floor grows normally
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 720 }
      })
    )
    expect(wrapper.style.height).toBe('720px')
  })

  test('data-layout=column uses the 1000px max-width default', () => {
    const container = document.createElement('div')
    container.id = 'column-width-test'
    container.setAttribute('data-layout', 'column')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#column-width-test', 'alice', { layout: 'column' })

    const iframe = document.querySelector('#column-width-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('1000px')
  })

  test('data-layout=column ignores data-min-height as a floor — shrinks below it', () => {
    const container = document.createElement('div')
    container.id = 'column-no-floor-test'
    container.setAttribute('data-layout', 'column')
    container.setAttribute('data-min-height', '500')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#column-no-floor-test', 'alice', { layout: 'column' })

    const iframe = document.querySelector('#column-no-floor-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // Column embeds track content height exactly — a posted height below the
    // (former) floor is applied verbatim.
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 300 }
      })
    )
    expect(wrapper.style.height).toBe('300px')
    expect(parseInt(wrapper.style.minHeight || '0', 10)).toBe(0)
  })

  test('explicit data-max-width overrides the layout default (legacy)', () => {
    const container = document.createElement('div')
    container.id = 'legacy-explicit-width'
    container.setAttribute('data-max-width', '900')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#legacy-explicit-width', 'alice')

    const iframe = document.querySelector('#legacy-explicit-width iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    expect(wrapper.style.maxWidth).toBe('900px')
  })
})

describe('ensureScrollable — max-height container caps at the max-height, not the placeholder', () => {
  test('a max-height-only container caps the wrapper at the max-height value', async () => {
    // Regression: ensureScrollable previously read container.clientHeight (the
    // 600px placeholder) and pinned the embed there, so it could never grow to
    // the embedder's max-height. It must read the computed max-height instead.
    const container = document.createElement('div')
    container.id = 'max-height-cap-test'
    container.style.maxHeight = '800px'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#max-height-cap-test', 'alice')

    const iframe = document.querySelector('#max-height-cap-test iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // ensureScrollable runs inside requestAnimationFrame — flush it.
    await new Promise((resolve) => requestAnimationFrame(() => resolve()))

    expect(wrapper.dataset.constrained).toBe('true')
    expect(wrapper.dataset.constraintHeight).toBe('800')

    // A posted height up to the 800px max-height is honoured (not capped at 600)
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 750 }
      })
    )
    expect(wrapper.style.height).toBe('750px')

    // Beyond the max-height it caps at 800
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 1200 }
      })
    )
    expect(wrapper.style.height).toBe('800px')
  })
})

describe('modal resize re-applies the cap on window shrink', () => {
  test('shrinking the viewport clamps the wrapper height down to the new max', () => {
    vi.useFakeTimers()

    window.TymeslotBooking.open('alice')

    const iframe = document.querySelector('#tymeslot-modal iframe[title="Booking Widget"]')
    const wrapper = iframe.parentNode

    // Simulate the iframe reporting a tall content height first.
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        source: iframe.contentWindow,
        data: { type: 'tymeslot-resize', height: 700 }
      })
    )

    // jsdom innerHeight defaults to 768 → modalContentMaxHeight = 668, so 700
    // is already capped to 668 by the resize handler.
    expect(wrapper.style.height).toBe('668px')

    // Shrink the window. iframe_embed.js would NOT re-post (height unchanged),
    // so the modal resize handler must re-apply the cap itself.
    window.innerHeight = 400
    window.dispatchEvent(new Event('resize'))
    vi.runAllTimers()

    // New cap = 400 - 100 = 300; the wrapper must be clamped down to it.
    expect(wrapper.dataset.constraintHeight).toBe('300')
    expect(wrapper.style.height).toBe('300px')

    vi.useRealTimers()
  })
})

describe('auto-init from data attributes (DOMContentLoaded)', () => {
  test('auto-initializes inline embed from #tymeslot-booking container', () => {
    const container = document.createElement('div')
    container.id = 'tymeslot-booking'
    container.setAttribute('data-username', 'auto-user')
    document.body.appendChild(container)

    // Trigger the auto-init that runs on DOMContentLoaded / readyState check.
    // Since embed.js already ran in beforeAll and the DOM was ready, we need
    // to manually call the public embed API to verify the same code path.
    // The initInlineEmbeds function is private, but we can verify via embed().
    window.TymeslotBooking.embed('#tymeslot-booking', 'auto-user')

    const iframe = container.querySelector('iframe')
    expect(iframe).not.toBeNull()
    expect(iframe.src).toContain('auto-user')
    expect(iframe.src).toContain('embed=1')
  })

  test('iframe URL includes parent-origin param with current page origin', () => {
    const container = document.createElement('div')
    container.id = 'origin-param-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#origin-param-test', 'alice')

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('parent-origin')).toBe(window.location.origin)
  })

  test('reads data-theme, data-primary-color, and data-locale from container', () => {
    const container = document.createElement('div')
    container.id = 'param-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#param-test', 'alice', {
      theme: '2',
      primaryColor: '#FF5733',
      locale: 'de'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('theme')).toBe('2')
    expect(url.searchParams.get('primary-color')).toBe('#FF5733')
    expect(url.searchParams.get('locale')).toBe('de')
  })
})

describe('parameter allowlist enforcement', () => {
  test('includes only allowed parameters in iframe URL', () => {
    const container = document.createElement('div')
    container.id = 'allowlist-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#allowlist-test', 'alice', {
      theme: '1',
      locale: 'en',
      primaryColor: '#14B8A6',
      // These should NOT appear in the URL
      malicious: '<script>alert(1)</script>',
      duration: '30',
      redirect: 'https://evil.com'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    // Allowed params present
    expect(url.searchParams.get('theme')).toBe('1')
    expect(url.searchParams.get('locale')).toBe('en')
    expect(url.searchParams.get('primary-color')).toBe('#14B8A6')

    // Disallowed params absent
    expect(url.searchParams.get('malicious')).toBeNull()
    expect(url.searchParams.get('duration')).toBeNull()
    expect(url.searchParams.get('redirect')).toBeNull()
  })

  test('rejects theme values that are not numeric', () => {
    const container = document.createElement('div')
    container.id = 'theme-reject'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#theme-reject', 'alice', {
      theme: 'evil<script>'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('theme')).toBeNull()
  })

  test('rejects primaryColor that does not match hex pattern', () => {
    const container = document.createElement('div')
    container.id = 'color-reject'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#color-reject', 'alice', {
      primaryColor: 'red'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('primary-color')).toBeNull()
  })

  test('rejects locale that does not match expected format', () => {
    const container = document.createElement('div')
    container.id = 'locale-reject'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#locale-reject', 'alice', {
      locale: 'not-a-valid-locale-string!!!'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('locale')).toBeNull()
  })

  test('passes a regional locale through to the iframe URL, in either spelling', () => {
    for (const locale of ['pt-PT', 'pt_PT']) {
      const container = document.createElement('div')
      container.id = `locale-${locale}`
      document.body.appendChild(container)

      window.TymeslotBooking.embed(`#locale-${locale}`, 'alice', { locale })

      const url = new URL(container.querySelector('iframe').src)
      expect(url.searchParams.get('locale')).toBe(locale)
    }
  })

  test('passes layout=column to the iframe URL', () => {
    const container = document.createElement('div')
    container.id = 'layout-column-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#layout-column-test', 'alice', {
      layout: 'column'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('layout')).toBe('column')
  })

  test('reads data-layout from auto-init container', () => {
    const container = document.createElement('div')
    container.id = 'data-layout-test'
    container.setAttribute('data-layout', 'column')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#data-layout-test', 'alice', {
      layout: container.getAttribute('data-layout')
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('layout')).toBe('column')
  })

  test('previewToken emits BOTH halves of the owner-preview contract', () => {
    const container = document.createElement('div')
    container.id = 'preview-token-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#preview-token-test', 'alice', {
      previewToken: 'test-token.fake-preview-payload.test_signature'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    // Without the token the server persists the meeting and mails the
    // attendee; without the display claim the dashboard iframe is refused by
    // CSP frame-ancestors. Neither half is useful alone, so both are appended
    // from one option or not at all.
    expect(url.searchParams.get('preview_token')).toBe('test-token.fake-preview-payload.test_signature')
    expect(url.searchParams.get('preview')).toBe('true')
  })

  test('omits both preview params when no previewToken is given', () => {
    const container = document.createElement('div')
    container.id = 'no-preview-token-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#no-preview-token-test', 'alice', { layout: 'column' })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('preview')).toBeNull()
    expect(url.searchParams.get('preview_token')).toBeNull()
  })

  test('rejects a previewToken that is not a three-segment signed token', () => {
    const container = document.createElement('div')
    container.id = 'preview-token-reject'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#preview-token-reject', 'alice', {
      previewToken: 'true&preview_token=../../evil'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('preview_token')).toBeNull()
    expect(url.searchParams.get('preview')).toBeNull()
  })

  test('carries the preview contract into the popup modal iframe', () => {
    window.TymeslotBooking.open('alice', {
      previewToken: 'test-token.fake-preview-payload.test_signature'
    })

    const iframe = document.querySelector('#tymeslot-modal iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('preview')).toBe('true')
    expect(url.searchParams.get('preview_token')).toBe('test-token.fake-preview-payload.test_signature')
  })

  test('rejects layout values outside the allowlist', () => {
    const container = document.createElement('div')
    container.id = 'layout-reject'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#layout-reject', 'alice', {
      layout: 'mosaic'
    })

    const iframe = container.querySelector('iframe')
    const url = new URL(iframe.src)

    expect(url.searchParams.get('layout')).toBeNull()
  })
})

describe('showError()', () => {
  test('renders error message in a container element', () => {
    const container = document.createElement('div')
    container.id = 'error-container'
    document.body.appendChild(container)

    window.TymeslotBooking.showError(container)

    expect(container.innerHTML).toContain('Booking')
  })

  test('accepts a CSS selector string', () => {
    const container = document.createElement('div')
    container.id = 'error-selector-test'
    document.body.appendChild(container)

    window.TymeslotBooking.showError('#error-selector-test')

    expect(container.innerHTML).not.toBe('')
  })

  test('does nothing for a non-matching selector', () => {
    // Should not throw
    expect(() => window.TymeslotBooking.showError('#does-not-exist')).not.toThrow()
  })
})

describe('iframe loading timeout and retry', () => {
  test('retries loading the iframe after timeout', () => {
    vi.useFakeTimers()

    const container = document.createElement('div')
    container.id = 'timeout-test'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#timeout-test', 'alice')

    const iframe = container.querySelector('iframe')
    expect(iframe).not.toBeNull()
    const originalSrc = iframe.src

    // Advance past the 15s timeout without firing iframe.onload
    vi.advanceTimersByTime(15000)

    // After first timeout, src should have changed (retry with _retry=1)
    expect(iframe.src).not.toBe(originalSrc)
    expect(iframe.src).toContain('_retry=1')
  })

  test('shows error after exhausting all retries', async () => {
    vi.useFakeTimers()

    const container = document.createElement('div')
    container.id = 'exhaust-retry'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#exhaust-retry', 'alice')

    const wrapper = container.querySelector('div') // the wrapper div
    expect(wrapper).not.toBeNull()

    // Advance through all retries: initial 15s + retry1 15s + retry2 15s
    vi.advanceTimersByTime(15000) // first timeout → retry 1
    vi.advanceTimersByTime(15000) // second timeout → retry 2
    vi.advanceTimersByTime(15000) // third timeout → show error

    // After all retries exhausted, error should be displayed
    expect(wrapper.textContent).toContain('taking too long')
  })

  test('cancels timeout when iframe loads successfully', () => {
    vi.useFakeTimers()

    const container = document.createElement('div')
    container.id = 'load-success'
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#load-success', 'alice')

    const iframe = container.querySelector('iframe')

    // Simulate successful load before timeout
    iframe.onload()

    expect(iframe.dataset.loaded).toBe('true')
    expect(iframe.style.opacity).toBe('1')

    // Advance past timeout — should not retry
    vi.advanceTimersByTime(15000)

    // No retry param should be added
    expect(iframe.src).not.toContain('_retry')
  })
})

describe('modal keyboard and focus management', () => {
  test('closes modal on Escape key press', async () => {
    vi.useFakeTimers()

    window.TymeslotBooking.open('alice')
    expect(document.getElementById('tymeslot-modal')).not.toBeNull()

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).toBeNull()
  })

  test('modal has correct ARIA attributes', () => {
    window.TymeslotBooking.open('alice')

    const modal = document.getElementById('tymeslot-modal')
    expect(modal.getAttribute('role')).toBe('dialog')
    expect(modal.getAttribute('aria-modal')).toBe('true')
    expect(modal.getAttribute('aria-label')).toBe('Booking Widget')
  })

  test('close button has accessible label', () => {
    window.TymeslotBooking.open('alice')

    const closeBtn = document.querySelector('#tymeslot-modal button[aria-label="Close booking widget"]')
    expect(closeBtn).not.toBeNull()
  })

  test('close button sits outside the booking frame, never over the page', () => {
    // The booking page keeps its own controls (the language switcher) in its
    // top corners, so the close button must not be laid over the iframe.
    window.TymeslotBooking.open('alice')

    const container = document.querySelector('#tymeslot-modal [data-tymeslot-container]')
    const closeBtn = container.querySelector('[data-tymeslot-close]')
    const frame = container.querySelector('[data-tymeslot-frame]')

    // Above the container's top edge, so the container must not clip it...
    expect(parseInt(closeBtn.style.top, 10)).toBeLessThan(0)
    expect(container.style.overflow).not.toBe('hidden')
    // ...and the frame clips the iframe to the rounded corners instead.
    expect(frame.querySelector('iframe[title="Booking Widget"]')).not.toBeNull()
    expect(frame.style.overflow).toBe('hidden')
  })

  test('full-screen sheet gives the close button its own top bar', () => {
    window.TymeslotBooking.open('alice')

    const css = document.getElementById('tymeslot-modal-styles').textContent
    expect(css).toContain('padding-top: 56px !important')
    expect(css).toMatch(/\[data-tymeslot-close\] \{top: 6px !important;/)
    expect(css).toContain('width: 44px !important')
  })

  test('full-screen sheet caps the frame at the viewport below the top bar', () => {
    const original = window.matchMedia
    window.matchMedia = (query) => ({ matches: query === '(max-width: 768px)', media: query })
    try {
      window.TymeslotBooking.open('alice')
      const wrapper = document.querySelector('#tymeslot-modal [data-tymeslot-frame]')
      expect(wrapper.dataset.constraintHeight).toBe(String(window.innerHeight - 56))
    } finally {
      window.matchMedia = original
    }
  })

  test('Tab on last focusable element wraps to first', () => {
    window.TymeslotBooking.open('alice')

    const modal = document.getElementById('tymeslot-modal')
    const focusable = modal.querySelectorAll('a[href], button:not([disabled]), textarea, input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"]), iframe')
    const last = focusable[focusable.length - 1]
    last.focus()

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true }))

    expect(document.activeElement).toBe(focusable[0])
  })

  test('Shift+Tab on first focusable element wraps to last', () => {
    window.TymeslotBooking.open('alice')

    const modal = document.getElementById('tymeslot-modal')
    const focusable = modal.querySelectorAll('a[href], button:not([disabled]), textarea, input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"]), iframe')
    focusable[0].focus()

    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true }))

    expect(document.activeElement).toBe(focusable[focusable.length - 1])
  })
})

describe('floating button options', () => {
  test('uses custom buttonColor when valid hex is provided', () => {
    window.TymeslotBooking.initFloating('alice', { buttonColor: '#FF0000' })

    const button = document.getElementById('tymeslot-floating-button')
    expect(button.style.background).toContain('rgb(255, 0, 0)')
  })

  test('falls back to default color for invalid buttonColor', () => {
    window.TymeslotBooking.initFloating('alice', { buttonColor: 'not-a-color' })

    const button = document.getElementById('tymeslot-floating-button')
    // Default turquoise #14B8A6
    expect(button.style.background).toContain('rgb(20, 184, 166)')
  })
})

describe('chrome text in the embed\'s language', () => {
  const FLOATING_LABELS = {
    en: 'Book a meeting',
    cs: 'Zarezervovat schůzku',
    de: 'Termin buchen',
    es: 'Reservar una reunión',
    fr: 'Réserver un rendez-vous',
    it: 'Prenota una riunione',
    nl: 'Plan een afspraak',
    pl: 'Zarezerwuj spotkanie',
    pt: 'Agendar reunião',
    uk: 'Забронювати зустріч'
  }

  for (const [locale, label] of Object.entries(FLOATING_LABELS)) {
    test(`the floating button is labelled in ${locale}`, () => {
      window.TymeslotBooking.initFloating('alice', { locale })

      const button = document.getElementById('tymeslot-floating-button')
      expect(button.getAttribute('aria-label')).toBe(label)
      expect(button.getAttribute('title')).toBe(label)
    })
  }

  test('an unsupported or missing locale falls back to English', () => {
    for (const locale of ['xx', 'ja', '', undefined]) {
      window.TymeslotBooking.initFloating('alice', { locale })
      expect(document.getElementById('tymeslot-floating-button').getAttribute('aria-label')).toBe(
        'Book a meeting'
      )
    }
  })

  test('a regional locale uses its language, in any case', () => {
    window.TymeslotBooking.initFloating('alice', { locale: 'PT-br' })
    expect(document.getElementById('tymeslot-floating-button').getAttribute('aria-label')).toBe(
      'Agendar reunião'
    )
  })

  test('European Portuguese has its own wording, whichever way the tag is written', () => {
    for (const locale of ['pt-PT', 'pt_PT', 'PT-pt']) {
      window.TymeslotBooking.initFloating('alice', { locale })
      expect(document.getElementById('tymeslot-floating-button').getAttribute('aria-label')).toBe(
        'Marcar reunião'
      )
    }
  })

  test('a region without strings of its own resolves to its language', () => {
    for (const [locale, label] of [
      ['pt-BR', 'Agendar reunião'],
      ['pt_AO', 'Agendar reunião'],
      ['de-AT', 'Termin buchen']
    ]) {
      window.TymeslotBooking.initFloating('alice', { locale })
      expect(document.getElementById('tymeslot-floating-button').getAttribute('aria-label')).toBe(
        label
      )
    }
  })

  test('the loading text of a pt-PT embed is European Portuguese', () => {
    const container = document.createElement('div')
    container.id = 'pt-pt-loading'
    container.setAttribute('data-locale', 'pt-PT')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#pt-pt-loading', 'alice', { locale: 'pt-PT' })

    expect(container.textContent).toContain('A carregar a página de marcações...')
  })

  test('the modal names itself and its close button in the locale, but the iframe title never changes', () => {
    window.TymeslotBooking.open('alice', { locale: 'de' })

    const modal = document.getElementById('tymeslot-modal')
    expect(modal.getAttribute('aria-label')).toBe('Buchungs-Widget')
    expect(modal.querySelector('[data-tymeslot-close]').getAttribute('aria-label')).toBe(
      'Buchungs-Widget schließen'
    )
    // The resize listener finds its iframes by this title.
    expect(modal.querySelector('iframe').getAttribute('title')).toBe('Booking Widget')
  })

  test('the loading text and the timeout error follow data-locale', () => {
    vi.useFakeTimers()
    const container = document.createElement('div')
    container.id = 'localised-timeout'
    container.setAttribute('data-locale', 'de')
    container.setAttribute('data-username', 'alice')
    document.body.appendChild(container)

    window.TymeslotBooking.embed('#localised-timeout', 'alice', { locale: 'de' })
    expect(container.textContent).toContain('Buchungsseite wird geladen...')

    vi.advanceTimersByTime(45000)

    expect(container.textContent).toContain('Das Buchungs-Widget lädt zu lange.')
    expect(container.textContent).toContain('Bitte prüfen Sie Ihre Verbindung')
  })

  test('showError reads the container\'s data-locale', () => {
    const container = document.createElement('div')
    container.setAttribute('data-locale', 'fr')
    document.body.appendChild(container)

    window.TymeslotBooking.showError(container)

    expect(container.textContent).toContain('Le widget de réservation met trop de temps')
  })

  describe('without a data-locale', () => {
    let languages
    let language

    beforeEach(() => {
      languages = vi.spyOn(window.navigator, 'languages', 'get')
      language = vi.spyOn(window.navigator, 'language', 'get')
    })

    afterEach(() => {
      languages.mockRestore()
      language.mockRestore()
      document.documentElement.removeAttribute('lang')
    })

    const buttonLabel = () => {
      window.TymeslotBooking.initFloating('alice', {})
      return document.getElementById('tymeslot-floating-button').getAttribute('aria-label')
    }

    test('follows the visitor\'s browser language', () => {
      languages.mockReturnValue(['de-AT', 'en'])
      language.mockReturnValue('de-AT')
      expect(buttonLabel()).toBe('Termin buchen')
    })

    test('follows a Portugal browser to European Portuguese, a Brazil one to Brazilian', () => {
      languages.mockReturnValue(['pt-PT', 'en'])
      expect(buttonLabel()).toBe('Marcar reunião')

      languages.mockReturnValue(['pt-BR', 'en'])
      expect(buttonLabel()).toBe('Agendar reunião')
    })

    test('uses a pt-PT html lang when no browser language is supported', () => {
      languages.mockReturnValue(['ja'])
      document.documentElement.setAttribute('lang', 'pt-PT')
      expect(buttonLabel()).toBe('Marcar reunião')
    })

    test('takes the first supported browser language', () => {
      languages.mockReturnValue(['ja', 'fr-CA', 'de'])
      expect(buttonLabel()).toBe('Réserver un rendez-vous')
    })

    test('falls back to navigator.language when navigator.languages is empty', () => {
      languages.mockReturnValue([])
      language.mockReturnValue('pl')
      expect(buttonLabel()).toBe('Zarezerwuj spotkanie')
    })

    test('uses the page\'s html lang when no browser language is supported', () => {
      languages.mockReturnValue(['ja'])
      document.documentElement.setAttribute('lang', 'es-ES')
      expect(buttonLabel()).toBe('Reservar una reunión')
    })

    test('an explicit locale beats the browser and the page', () => {
      languages.mockReturnValue(['de'])
      document.documentElement.setAttribute('lang', 'fr')
      window.TymeslotBooking.initFloating('alice', { locale: 'it' })
      expect(document.getElementById('tymeslot-floating-button').getAttribute('aria-label')).toBe(
        'Prenota una riunione'
      )
    })

    test('takes Dutch from the browser, as the booking page does', () => {
      languages.mockReturnValue(['nl-BE', 'de'])
      expect(buttonLabel()).toBe('Plan een afspraak')
    })

    test('is English when nothing supported is offered', () => {
      languages.mockReturnValue(['ja'])
      language.mockReturnValue('ja')
      document.documentElement.setAttribute('lang', 'ko')
      expect(buttonLabel()).toBe('Book a meeting')
    })
  })

  test('English remains the default wording', () => {
    const container = document.createElement('div')
    document.body.appendChild(container)

    window.TymeslotBooking.showError(container)

    expect(container.textContent).toContain('Booking widget is taking too long to load.')
  })
})


describe('Escape relayed from the booking frame', () => {
  function escapeFrom(source, origin = window.location.origin) {
    window.dispatchEvent(
      new MessageEvent('message', { origin, source, data: { type: 'tymeslot-escape' } })
    )
  }

  test("closes the popup when its own frame relays Escape, and restores the trigger's focus", async () => {
    vi.useFakeTimers()
    const trigger = document.createElement('button')
    document.body.appendChild(trigger)
    trigger.focus()

    window.TymeslotBooking.open('alice')
    const iframe = document.querySelector('#tymeslot-modal iframe[title="Booking Widget"]')
    escapeFrom(iframe.contentWindow)
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).toBeNull()
    expect(document.activeElement).toBe(trigger)
  })

  test('ignores an inline embed relaying Escape while the popup is open', async () => {
    vi.useFakeTimers()
    const container = document.createElement('div')
    container.id = 'booking-container'
    document.body.appendChild(container)
    window.TymeslotBooking.embed('#booking-container', 'alice')
    const inline = container.querySelector('iframe[title="Booking Widget"]')

    window.TymeslotBooking.open('alice')
    escapeFrom(inline.contentWindow)
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).not.toBeNull()
  })

  test('ignores Escape relayed from another origin', async () => {
    vi.useFakeTimers()
    window.TymeslotBooking.open('alice')
    const iframe = document.querySelector('#tymeslot-modal iframe[title="Booking Widget"]')

    escapeFrom(iframe.contentWindow, 'https://evil.example')
    await vi.runAllTimersAsync()

    expect(document.getElementById('tymeslot-modal')).not.toBeNull()
  })

  test('does nothing without an open popup', () => {
    expect(() => escapeFrom(window)).not.toThrow()
  })
})

describe('booking success message', () => {
  let iframe
  let ackSpy
  let assignSpy
  let realLocation

  function embedIframe() {
    const container = document.createElement('div')
    container.id = 'success-test'
    document.body.appendChild(container)
    window.TymeslotBooking.embed('#success-test', 'alice')
    return document.querySelector('#success-test iframe[title="Booking Widget"]')
  }

  function postSuccess({ origin = window.location.origin, source, data, redirectUrl } = {}) {
    window.dispatchEvent(
      new MessageEvent('message', {
        origin,
        source: source === undefined ? iframe.contentWindow : source,
        data: { type: 'tymeslot-booking-success', data, redirectUrl }
      })
    )
  }

  // Lets the callback's Promise chain settle before asserting.
  const flush = () => new Promise(resolve => setTimeout(resolve, 0))

  beforeEach(() => {
    iframe = embedIframe()
    ackSpy = vi.spyOn(iframe.contentWindow, 'postMessage').mockImplementation(() => {})
    // jsdom's location.assign cannot be spied on, so the whole location is
    // stood in for once the iframe (which reads the real origin) exists.
    realLocation = window.location
    assignSpy = vi.fn()
    vi.spyOn(window, 'location', 'get').mockReturnValue({
      origin: realLocation.origin,
      href: realLocation.href,
      assign: assignSpy
    })
  })

  afterEach(() => {
    vi.restoreAllMocks()
    vi.useRealTimers()
    delete window.tymeslotSettings
  })

  test('acks to the frame with the Tymeslot origin, calls onSuccess with the data, then redirects', async () => {
    const onSuccess = vi.fn()
    window.tymeslotSettings = { onSuccess }
    const data = { eventTypeName: 'Intro', inviteeEmail: 'ada@example.com' }

    postSuccess({ data, redirectUrl: 'https://host.example/thanks?x=1' })
    await flush()

    expect(ackSpy).toHaveBeenCalledWith({ type: 'tymeslot-booking-success-ack' }, realLocation.origin)
    expect(onSuccess).toHaveBeenCalledWith(data)
    expect(assignSpy).toHaveBeenCalledWith('https://host.example/thanks?x=1')
  })

  test('reads tymeslotSettings at message time, so it may be defined after the script loaded', async () => {
    const onSuccess = vi.fn()
    postSuccess({ data: { a: 1 }, redirectUrl: null })
    await flush()
    window.tymeslotSettings = { onSuccess }
    postSuccess({ data: { a: 2 }, redirectUrl: null })
    await flush()

    expect(onSuccess).toHaveBeenCalledTimes(1)
    expect(onSuccess).toHaveBeenCalledWith({ a: 2 })
  })

  test('works for a modal embed', async () => {
    document.body.innerHTML = ''
    window.TymeslotBooking.open('alice')
    const modalIframe = document.querySelector('#tymeslot-modal iframe')
    const modalAck = vi.spyOn(modalIframe.contentWindow, 'postMessage').mockImplementation(() => {})
    const onSuccess = vi.fn()
    window.tymeslotSettings = { onSuccess }

    postSuccess({ source: modalIframe.contentWindow, data: { m: 1 }, redirectUrl: null })
    await flush()

    expect(modalAck).toHaveBeenCalledTimes(1)
    expect(onSuccess).toHaveBeenCalledWith({ m: 1 })
  })

  test('ignores a message from another origin', async () => {
    const onSuccess = vi.fn()
    window.tymeslotSettings = { onSuccess }

    postSuccess({ origin: 'https://evil.example', data: {}, redirectUrl: 'https://host.example/' })
    await flush()

    expect(ackSpy).not.toHaveBeenCalled()
    expect(onSuccess).not.toHaveBeenCalled()
    expect(assignSpy).not.toHaveBeenCalled()
  })

  test('ignores a message from a frame this script did not create', async () => {
    const foreign = document.createElement('iframe')
    document.body.appendChild(foreign)
    const onSuccess = vi.fn()
    window.tymeslotSettings = { onSuccess }

    postSuccess({ source: foreign.contentWindow, data: {}, redirectUrl: 'https://host.example/' })
    await flush()

    expect(ackSpy).not.toHaveBeenCalled()
    expect(onSuccess).not.toHaveBeenCalled()
    expect(assignSpy).not.toHaveBeenCalled()
  })

  test('calls onSuccess once when a second snippet loaded the script again', async () => {
    const firstCopy = window.TymeslotBooking
    try {
      loadEmbedScript()
      const onSuccess = vi.fn()
      window.tymeslotSettings = { onSuccess }

      postSuccess({ data: {}, redirectUrl: 'https://host.example/' })
      await flush()

      expect(onSuccess).toHaveBeenCalledTimes(1)
      expect(ackSpy).toHaveBeenCalledTimes(1)
      expect(assignSpy).toHaveBeenCalledTimes(1)
    } finally {
      window.TymeslotBooking = firstCopy
    }
  })

  test('waits for a Promise from onSuccess before redirecting', async () => {
    let resolveCallback
    window.tymeslotSettings = {
      onSuccess: () => new Promise(resolve => { resolveCallback = resolve })
    }

    postSuccess({ data: {}, redirectUrl: 'https://host.example/thanks' })
    await flush()
    expect(assignSpy).not.toHaveBeenCalled()

    resolveCallback()
    await flush()
    expect(assignSpy).toHaveBeenCalledWith('https://host.example/thanks')
  })

  test('redirects after 2 s when the Promise from onSuccess never settles', async () => {
    vi.useFakeTimers()
    window.tymeslotSettings = { onSuccess: () => new Promise(() => {}) }

    postSuccess({ data: {}, redirectUrl: 'https://host.example/thanks' })
    await vi.advanceTimersByTimeAsync(1999)
    expect(assignSpy).not.toHaveBeenCalled()

    await vi.advanceTimersByTimeAsync(1)
    expect(assignSpy).toHaveBeenCalledWith('https://host.example/thanks')
  })

  test('still redirects when onSuccess throws or its Promise rejects', async () => {
    const consoleSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    window.tymeslotSettings = { onSuccess: () => { throw new Error('boom') } }
    postSuccess({ data: {}, redirectUrl: 'https://host.example/a' })
    await flush()
    expect(assignSpy).toHaveBeenCalledWith('https://host.example/a')
    expect(consoleSpy).toHaveBeenCalled()

    window.tymeslotSettings = { onSuccess: () => Promise.reject(new Error('nope')) }
    postSuccess({ data: {}, redirectUrl: 'https://host.example/b' })
    await flush()
    expect(assignSpy).toHaveBeenCalledWith('https://host.example/b')
  })

  test('does not navigate when redirectUrl is null', async () => {
    const onSuccess = vi.fn()
    window.tymeslotSettings = { onSuccess }

    postSuccess({ data: { a: 1 }, redirectUrl: null })
    await flush()

    expect(ackSpy).toHaveBeenCalledTimes(1)
    expect(onSuccess).toHaveBeenCalledTimes(1)
    expect(assignSpy).not.toHaveBeenCalled()
  })

  test('refuses a redirectUrl without an http(s) scheme', async () => {
    postSuccess({ data: {}, redirectUrl: 'javascript:alert(1)' })
    postSuccess({ data: {}, redirectUrl: 'data:text/html,hi' })
    postSuccess({ data: {}, redirectUrl: '//host.example/thanks' })
    await flush()

    expect(assignSpy).not.toHaveBeenCalled()
  })
})

describe('UTM tags of the host page', () => {
  const UTM = {
    utm_source: 'newsletter',
    utm_medium: 'email',
    utm_campaign: 'autumn sale',
    utm_content: 'hero&cta',
    utm_term: 'booking'
  }

  function setHostQuery(query) {
    window.history.replaceState({}, '', '/host-page' + query)
  }

  function iframeParams(selector) {
    return new URL(document.querySelector(selector).src).searchParams
  }

  afterEach(() => {
    window.history.replaceState({}, '', '/')
  })

  test('forwards all five utm params into an inline embed', () => {
    setHostQuery('?' + new URLSearchParams(UTM).toString())
    const container = document.createElement('div')
    container.id = 'utm-inline'
    document.body.appendChild(container)
    window.TymeslotBooking.embed('#utm-inline', 'alice')

    const params = iframeParams('#utm-inline iframe')
    Object.entries(UTM).forEach(([key, value]) => {
      expect(params.get(key)).toBe(value)
    })
    expect(params.get('embed')).toBe('1')
  })

  test('forwards utm params into a modal embed', () => {
    setHostQuery('?utm_source=ads&utm_campaign=q4')
    window.TymeslotBooking.open('alice')

    const params = iframeParams('#tymeslot-modal iframe')
    expect(params.get('utm_source')).toBe('ads')
    expect(params.get('utm_campaign')).toBe('q4')
  })

  test('forwards utm params into the modal a floating button opens', () => {
    setHostQuery('?utm_medium=cpc')
    window.TymeslotBooking.initFloating('alice')
    document.getElementById('tymeslot-floating-button').click()

    expect(iframeParams('#tymeslot-modal iframe').get('utm_medium')).toBe('cpc')
  })

  test('forwards only the five utm params, and only those present', () => {
    setHostQuery('?utm_source=ads&utm_id=7&gclid=abc&ref=x&utm_term=')
    window.TymeslotBooking.open('alice')

    const params = iframeParams('#tymeslot-modal iframe')
    expect(params.get('utm_source')).toBe('ads')
    ;['utm_id', 'gclid', 'ref', 'utm_term', 'utm_medium', 'utm_campaign', 'utm_content'].forEach(key => {
      expect(params.has(key)).toBe(false)
    })
  })

  test('adds no utm params when the host page has none', () => {
    setHostQuery('')
    window.TymeslotBooking.open('alice')

    const keys = Array.from(iframeParams('#tymeslot-modal iframe').keys())
    expect(keys.filter(key => key.startsWith('utm_'))).toEqual([])
  })
})
