/**
 * Arrow-key focus through the poll form's week grid (`AvailabilityWeek`).
 *
 * The grid is a single Tab stop: one time carries `tabindex="0"`, the rest
 * `-1`. Left and Right move along the days, Up and Down along the times, Home
 * and End to the ends of the row, and with Control to the ends of the grid.
 * Past times are disabled and cannot take focus, so every move skips them,
 * and a move with nowhere to go stays put.
 *
 * The server draws the stop on the first time that can be picked and knows
 * nothing of where it has moved to since, so a patch puts it back there;
 * `updated` returns it to the time the host left it on. A week without that
 * time starts again from its first one.
 *
 * Times are read from `data-at` ("2026-01-31T09:30"), in document order: a
 * row of days for each time.
 */

const timeOf = (cell) => cell.dataset.at.slice(11)

/**
 * The cell `key` moves to from `current`, or null when there is none.
 *
 * @param {HTMLButtonElement[]} cells in document order
 * @param {HTMLButtonElement} current
 * @param {string} key
 * @param {boolean} wholeGrid whether Home and End span the grid, not the row
 */
function destination(cells, current, key, wholeGrid) {
  const row = cells.filter((cell) => timeOf(cell) === timeOf(current))
  const column = cells.filter((cell) => cell.dataset.at.slice(0, 10) === current.dataset.at.slice(0, 10))
  const open = (cell) => !cell.disabled
  const after = (line) => line.slice(line.indexOf(current) + 1).find(open)
  const before = (line) => line.slice(0, line.indexOf(current)).findLast(open)

  switch (key) {
    case "ArrowRight": return after(row)
    case "ArrowLeft": return before(row)
    case "ArrowDown": return after(column)
    case "ArrowUp": return before(column)
    case "Home": return (wholeGrid ? cells : row).find(open)
    case "End": return (wholeGrid ? cells : row).findLast(open)
  }
}

const KEYS = ["ArrowRight", "ArrowLeft", "ArrowDown", "ArrowUp", "Home", "End"]

export const WeekGridKeys = {
  mounted() {
    this.handleKeydown = (event) => {
      const current = event.target.closest("[data-at]")
      if (!current || !KEYS.includes(event.key)) return

      // Alt, Meta and Control with an arrow belong to the browser and the system.
      const jump = event.key === "Home" || event.key === "End"
      if (event.altKey || event.metaKey || event.shiftKey || (event.ctrlKey && !jump)) return

      event.preventDefault()
      destination(this.cells(), current, event.key, event.ctrlKey)?.focus()
    }

    // However a time takes focus, by key or by pointer, the stop follows it.
    this.handleFocusin = (event) => {
      const cell = event.target.closest("[data-at]")
      if (cell) this.moveStop(cell)
    }

    this.el.addEventListener("keydown", this.handleKeydown)
    this.el.addEventListener("focusin", this.handleFocusin)
  },

  updated() {
    const open = this.cells().filter((cell) => !cell.disabled)
    this.moveStop(open.find((cell) => cell.dataset.at === this.stop) || open[0])
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.handleKeydown)
    this.el.removeEventListener("focusin", this.handleFocusin)
  },

  cells() {
    return Array.from(this.el.querySelectorAll("[data-at]"))
  },

  moveStop(stop) {
    this.stop = stop?.dataset.at
    this.cells().forEach((cell) => cell.setAttribute("tabindex", cell === stop ? "0" : "-1"))
  },
}
