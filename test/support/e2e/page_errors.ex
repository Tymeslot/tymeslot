defmodule TymeslotWeb.E2E.PageErrors do
  @moduledoc """
  Fails a browser test whose page threw an uncaught exception or wrote to
  `console.error`, as a JavaScript error is a bug the test has walked past
  even when every assertion held.

  `watch!/2` starts a recorder subscribed to the session's browser context,
  and so to every page in it, popups included, and checks it when the test
  ends. A resource the browser could not load ("Failed to load resource:
  ...") is the network's report, not the page's JavaScript, and is not
  counted; a test about a missing resource asserts on that itself.

  A test whose page logs an error on purpose names it in a tag, as a
  substring of the message:

      @tag expected_page_errors: ["Email logo conversion failed"]

  Each expected error must then appear, so the tag is an assertion that the
  page reported it, not only a pass for it.
  """

  use GenServer

  alias ExUnit.Callbacks
  alias PhoenixTest.Playwright.Config
  alias PlaywrightEx.BrowserContext
  alias PlaywrightEx.Frame

  @ignored_prefixes ["Failed to load resource"]

  # How long the page is given, after the test's last browser call, to
  # raise what it was about to: a hook's timer, a LiveView reply landing just
  # after the final click. Timers due sooner fire first, as the browser runs
  # them in order of their deadlines.
  @settle "new Promise(resolve => setTimeout(resolve, 50))"

  # A page held by an open dialog never settles; teardown waits no longer.
  @settle_timeout 2_000

  @doc """
  Records the page errors of `conn`'s browser context until the test ends,
  then fails the test if there were any besides the `expected` ones, or if
  an expected one never came. Call it from the test process.
  """
  @spec watch!(PhoenixTest.Playwright.t(), [String.t()]) :: :ok
  def watch!(conn, expected \\ []) do
    unless is_list(expected) and Enum.all?(expected, &is_binary/1) do
      raise ArgumentError,
            "@tag expected_page_errors takes a list of message substrings, got: " <>
              inspect(expected)
    end

    {:ok, pid} = GenServer.start(__MODULE__, conn.context_id)

    # Console messages are dispatched for every page once the context asks
    # for them; the session subscribes only its first page.
    {:ok, _subscription} =
      BrowserContext.update_subscription(conn.context_id,
        event: :console,
        enabled: true,
        timeout: Config.global(:timeout)
      )

    # Registered after the session's own callback that closes the context,
    # so it runs first, while the page can still answer.
    Callbacks.on_exit(fn ->
      settle(conn.frame_id)
      errors = GenServer.call(pid, :errors)
      GenServer.stop(pid)
      check!(errors, expected)
    end)

    :ok
  end

  # A test that closed its page leaves nothing to settle, and that is no
  # failure of its own: the errors recorded so far are still checked.
  defp settle(frame_id) do
    Frame.evaluate(frame_id, expression: @settle, is_function: false, timeout: @settle_timeout)
  catch
    :exit, _reason -> :ok
  end

  defp check!(errors, expected) do
    unexpected =
      Enum.reject(errors, fn error -> Enum.any?(expected, &String.contains?(error, &1)) end)

    missing = Enum.reject(expected, fn text -> Enum.any?(errors, &String.contains?(&1, text)) end)

    if unexpected != [] do
      raise ExUnit.AssertionError,
        message: "JavaScript errors in the page:\n\n" <> bullets(unexpected)
    end

    if missing != [] do
      raise ExUnit.AssertionError,
        message: "Expected JavaScript errors the page never reported:\n\n" <> bullets(missing)
    end
  end

  defp bullets(lines), do: Enum.map_join(lines, "\n", &"  - #{&1}")

  @impl GenServer
  def init(context_id) do
    PlaywrightEx.subscribe(context_id, pid: self())
    {:ok, []}
  end

  @impl GenServer
  def handle_call(:errors, _from, errors), do: {:reply, Enum.reverse(errors), errors}

  @impl GenServer
  def handle_info({:playwright_msg, %{method: :page_error, params: params}}, errors) do
    {:noreply, [describe_page_error(params) | errors]}
  end

  def handle_info(
        {:playwright_msg, %{method: :console, params: %{type: "error", text: text}}},
        errors
      ) do
    if String.starts_with?(text, @ignored_prefixes),
      do: {:noreply, errors},
      else: {:noreply, ["console.error: " <> text | errors]}
  end

  def handle_info({:playwright_msg, _msg}, errors), do: {:noreply, errors}

  defp describe_page_error(%{error: %{error: %{message: message} = error}}),
    do: "uncaught #{error[:name] || "Error"}: #{message}"

  defp describe_page_error(params), do: "uncaught exception: #{inspect(params)}"
end
