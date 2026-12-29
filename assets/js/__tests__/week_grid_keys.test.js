/**
 * Tests for the `WeekGridKeys` hook, the arrow-key focus through the poll
 * form's week of times. The browser suite (`PollWeekGridTest`) covers Tab,
 * Enter and the server's patches.
 */

import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { WeekGridKeys } from '../hooks/week_grid_keys'

const DAYS = ['2030-05-06', '2030-05-07', '2030-05-08']
const TIMES = ['09:00', '09:30', '10:00']

// The first day is past until 10:00; a time on the second day is out too, as
// one skipped by a clock change is.
const PAST = ['2030-05-06T09:00', '2030-05-06T09:30', '2030-05-07T09:30']

describe('WeekGridKeys', () => {
  let root, hook

  const cell = (at) => root.querySelector(`[data-at="${at}"]`)
  const stops = () => Array.from(root.querySelectorAll('[tabindex="0"]'), (el) => el.dataset.at)
  const focused = () => document.activeElement.dataset.at

  // As the server draws it: the stop on the first time that is not past.
  function draw(days = DAYS, past = PAST) {
    const values = TIMES.flatMap((time) => days.map((day) => `${day}T${time}`))
    const first = values.find((at) => !past.includes(at))
    root.innerHTML = values
      .map(
        (at) =>
          `<button data-at="${at}" tabindex="${at === first ? 0 : -1}" ${past.includes(at) ? 'disabled' : ''}></button>`
      )
      .join('')
  }

  function press(key, from, modifiers = {}) {
    cell(from).focus()
    const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true, ...modifiers })
    cell(from).dispatchEvent(event)
    return event
  }

  beforeEach(() => {
    document.body.innerHTML = '<div id="week"></div>'
    root = document.getElementById('week')
    draw()
    hook = Object.assign(Object.create(WeekGridKeys), { el: root })
    hook.mounted()
  })

  afterEach(() => hook.destroyed())

  it.each([
    ['ArrowRight', '2030-05-07T09:00', '2030-05-08T09:00'],
    ['ArrowLeft', '2030-05-08T10:00', '2030-05-07T10:00'],
    ['ArrowDown', '2030-05-08T09:00', '2030-05-08T09:30'],
    ['ArrowUp', '2030-05-08T10:00', '2030-05-08T09:30'],
    ['Home', '2030-05-08T10:00', '2030-05-06T10:00'],
    ['End', '2030-05-06T10:00', '2030-05-08T10:00'],
  ])('%s moves from %s to %s, and the one tab stop with it', (key, from, to) => {
    expect(press(key, from).defaultPrevented).toBe(true)
    expect(focused()).toBe(to)
    expect(stops()).toEqual([to])
  })

  it('skips past times', () => {
    press('ArrowDown', '2030-05-07T09:00')
    expect(focused()).toBe('2030-05-07T10:00')

    press('ArrowUp', '2030-05-07T10:00')
    expect(focused()).toBe('2030-05-07T09:00')

    press('Home', '2030-05-08T09:00')
    expect(focused()).toBe('2030-05-07T09:00')
  })

  it('stays put, without wrapping, where there is nowhere to go', () => {
    press('ArrowRight', '2030-05-08T09:00')
    expect(focused()).toBe('2030-05-08T09:00')

    press('ArrowUp', '2030-05-06T10:00')
    expect(focused()).toBe('2030-05-06T10:00')
  })

  it('goes to the ends of the grid with Control', () => {
    press('End', '2030-05-07T09:00', { ctrlKey: true })
    expect(focused()).toBe('2030-05-08T10:00')

    press('Home', '2030-05-08T10:00', { ctrlKey: true })
    expect(focused()).toBe('2030-05-07T09:00')
  })

  it('leaves other keys, and shortcuts made with the arrows, to the browser', () => {
    expect(press('Tab', '2030-05-07T09:00').defaultPrevented).toBe(false)
    expect(press('Enter', '2030-05-07T09:00').defaultPrevented).toBe(false)
    expect(press('ArrowRight', '2030-05-07T09:00', { altKey: true }).defaultPrevented).toBe(false)
    expect(press('ArrowRight', '2030-05-07T09:00', { ctrlKey: true }).defaultPrevented).toBe(false)
    expect(focused()).toBe('2030-05-07T09:00')
  })

  it('puts the tab stop back where the host left it after a patch', () => {
    cell('2030-05-08T09:30').focus()

    draw()
    hook.updated()

    expect(stops()).toEqual(['2030-05-08T09:30'])
  })

  it('starts again from the first open time when the one it was on is gone or past', () => {
    cell('2030-05-08T09:30').focus()
    draw(DAYS, [...PAST, '2030-05-08T09:30'])
    hook.updated()
    expect(stops()).toEqual(['2030-05-07T09:00'])

    draw(['2030-05-13', '2030-05-14', '2030-05-15'])
    hook.updated()
    expect(stops()).toEqual(['2030-05-13T09:00'])
  })
})
