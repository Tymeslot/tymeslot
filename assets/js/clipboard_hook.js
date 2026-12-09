import { copyText } from "./copy_text"

// Copies the text the server sends with a `copy-to-clipboard` event.
export const ClipboardCopy = {
  mounted() {
    this.handleEvent("copy-to-clipboard", ({ text }) => copyText(text));
  }
};
