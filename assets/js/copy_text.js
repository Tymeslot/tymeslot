// Puts text on the clipboard, for every copy action on the page.
//
// The browser offers navigator.clipboard only in a secure context, so a page
// served over plain HTTP has none, and a write can be refused where it exists.
// Either way the text is copied the older way instead, with execCommand on a
// selected textarea.

// The textarea joins the dialog that holds the focus, if there is one: focus
// cannot leave an open modal dialog, and a textarea without it copies nothing.
function copyBySelection(text, trigger) {
  const focused = trigger || document.activeElement
  const host = focused?.closest('dialog, [role="dialog"]') || document.body

  const textarea = document.createElement("textarea")
  textarea.value = text
  // Keeps the on-screen keyboard of a phone closed.
  textarea.readOnly = true
  Object.assign(textarea.style, { position: "fixed", top: "0", left: "0", opacity: "0" })
  host.appendChild(textarea)

  try {
    textarea.focus({ preventScroll: true })
    textarea.select()
    // iOS Safari copies nothing from select() alone.
    textarea.setSelectionRange(0, text.length)
    return document.execCommand("copy")
  } catch (_error) {
    return false
  } finally {
    textarea.remove()
    focused?.focus({ preventScroll: true })
  }
}

// Resolves to whether the text was copied. `trigger` is the button that asked
// for the copy, which has the focus afterwards; without one, the focus returns
// to wherever it was.
export async function copyText(text, trigger) {
  if (navigator.clipboard) {
    try {
      await navigator.clipboard.writeText(text)
      return true
    } catch (_error) {
      // Refused: the selection may still be allowed to copy.
    }
  }

  return copyBySelection(text, trigger)
}
