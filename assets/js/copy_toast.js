// The toast every copy button answers with, raised in the browser with no
// round trip to the server. `kind` ("info" or "error") alone picks its look,
// as the message is in the user's language.

const EVENT = "tymeslot:clip-copy";
const SUCCESS = "Copied to clipboard!";
const FAILURE = "Couldn't copy. Your browser blocked the clipboard.";

export function announceCopied(message) {
  announce(message || SUCCESS, "info");
}

// Without a message of the button's own, the failure is worded by the page:
// the flash group, which every LiveView renders, carries the translated text.
export function announceCopyFailed(message) {
  const page = document.querySelector("[data-copy-failure]");
  announce(message || page?.dataset.copyFailure || FAILURE, "error");
}

function announce(message, kind) {
  window.dispatchEvent(new CustomEvent(EVENT, { detail: { message, kind } }));
}

export function installCopyToast() {
  window.addEventListener(EVENT, showToast);
}

function showToast(e) {
  const { message, kind } = e.detail;
  const isError = kind === "error";

  const container = document.getElementById("flash-group") || document.body;
  const toast = document.createElement("div");

  toast.className = `fixed top-4 right-4 z-[10060] w-80 sm:w-96 rounded-2xl p-5 shadow-2xl border-2 transition-all duration-500 transform translate-y-4 opacity-0 scale-95 cursor-pointer ${
    isError
      ? "bg-red-50 border-red-100 text-red-900 shadow-red-500/10"
      : "bg-white border-turquoise-100 text-slate-900 shadow-turquoise-500/10"
  }`;

  toast.innerHTML = `
    <div class="relative z-10 flex items-start gap-4">
      <div class="shrink-0 w-10 h-10 rounded-xl flex items-center justify-center shadow-sm border ${
        isError ? "bg-white border-red-100 text-red-500" : "bg-turquoise-50 border-turquoise-100 text-turquoise-600"
      }">
        <svg class="h-6 w-6" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2.5" d="${
            isError
              ? "M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-2.5L13.732 4c-.77-.833-1.964-.833-2.732 0L3.732 16.5c-.77.833.192 2.5 1.732 2.5z"
              : "M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
          }" />
        </svg>
      </div>
      <div class="flex-1 min-w-0">
        <p class="text-sm font-bold leading-relaxed"></p>
      </div>
    </div>
  `;
  toast.querySelector("p").textContent = message;

  container.appendChild(toast);

  setTimeout(() => {
    toast.classList.remove("translate-y-4", "opacity-0", "scale-95");
    toast.classList.add("translate-y-0", "opacity-100", "scale-100");
  }, 20);

  const removeToast = () => {
    toast.classList.add("opacity-0", "translate-y-4", "scale-95");
    toast.classList.remove("opacity-100", "translate-y-0", "scale-100");
    setTimeout(() => toast.remove(), 500);
  };

  toast.addEventListener("click", removeToast);
  setTimeout(removeToast, 5000);
}
