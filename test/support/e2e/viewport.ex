defmodule TymeslotWeb.E2E.Viewport do
  @moduledoc """
  Sizes the browser by its viewport, the area the page is laid out in, rather
  than by its window.

  WebDriver sets the size of the window, and headless Chrome takes its own
  frame out of that: the toolbar, and on Chrome for Testing an infobar as
  well. A 1280 by 800 window lays the page out at 1280 by 657 on one build
  and at 1280 by 600 on another, enough to tip a booking page into its
  short-screen layout. Every size in the suite means the viewport, so
  `TymeslotWeb.BrowserCase` imports `resize_window/3` from here in place of
  `Wallaby.Browser.resize_window/3`, and `fit_session/1` starts each session
  at a 1280 by 800 viewport.
  """

  alias Wallaby.Browser

  @default_width 1280
  @default_height 800

  # The frame can change with the width (an infobar wraps on a narrow
  # window), so a size is corrected until it holds, a few times at most.
  @attempts 3

  # Chrome applies a new window size to the page a little after WebDriver
  # answers, so a viewport read at once can still belong to the old size, and
  # correcting from it overshoots. The script waits, up to `@settle_ms`, for
  # the page to report the window just set. Chrome keeps a window at least
  # `@min_window_width` wide while the viewport still takes a narrower width,
  # so a narrow window reports that minimum instead.
  @settle_ms 2_000
  @min_window_width 500

  @measure_js """
  const [width, height, settleMs, done] = arguments;
  const started = performance.now();
  const check = () => {
    const settled = window.outerWidth === width && window.outerHeight === height;
    if (settled || performance.now() - started > settleMs) {
      done([window.innerWidth, window.innerHeight]);
    } else {
      setTimeout(check, 10);
    }
  };
  check();
  """

  @doc """
  Resizes the browser so that its viewport is `width` by `height` CSS pixels.
  """
  @spec resize_window(Wallaby.Session.t(), pos_integer(), pos_integer()) :: Wallaby.Session.t()
  def resize_window(session, width, height) do
    fit(session, {width, height}, {width, height}, @attempts)
  end

  @doc """
  Gives a feature's session, or each of its `@sessions`, the default viewport.
  Wallaby's own default sets the window to that size instead.
  """
  @spec fit_session(map()) :: :ok
  def fit_session(%{session: session}), do: fit_session(%{sessions: [session]})

  def fit_session(%{sessions: sessions}) do
    Enum.each(sessions, &resize_window(&1, @default_width, @default_height))
  end

  def fit_session(_context), do: :ok

  defp fit(session, {width, height} = target, {window_width, window_height}, attempts) do
    session = Browser.resize_window(session, window_width, window_height)

    case viewport(session, {window_width, window_height}) do
      ^target ->
        session

      {inner_width, inner_height} when attempts > 1 ->
        window = {window_width + width - inner_width, window_height + height - inner_height}
        fit(session, target, window, attempts - 1)

      actual ->
        raise "asked for a #{inspect(target)} viewport and the browser gave #{inspect(actual)}"
    end
  end

  defp viewport(session, {window_width, window_height}) do
    Browser.execute_script_async(
      session,
      @measure_js,
      [max(window_width, @min_window_width), window_height, @settle_ms],
      &send(self(), {:viewport, &1})
    )

    receive do
      {:viewport, [inner_width, inner_height]} -> {inner_width, inner_height}
    after
      0 -> raise "the browser did not report its viewport"
    end
  end
end
