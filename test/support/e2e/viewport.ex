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

  @measure_js "return [window.innerWidth, window.innerHeight]"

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

    case viewport(session) do
      ^target ->
        session

      {inner_width, inner_height} when attempts > 1 ->
        window = {window_width + width - inner_width, window_height + height - inner_height}
        fit(session, target, window, attempts - 1)

      actual ->
        raise "asked for a #{inspect(target)} viewport and the browser gave #{inspect(actual)}"
    end
  end

  defp viewport(session) do
    Browser.execute_script(session, @measure_js, [], &send(self(), {:viewport, &1}))

    receive do
      {:viewport, [width, height]} -> {width, height}
    after
      0 -> raise "the browser did not report its viewport"
    end
  end
end
