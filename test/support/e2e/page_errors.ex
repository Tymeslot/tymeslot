defmodule TymeslotWeb.E2E.PageErrors do
  @moduledoc """
  Fails a browser test whose page threw an uncaught exception or wrote to
  `console.error`, as a JavaScript error is a bug the test has walked past
  even when every assertion held.

  `watch!/2` starts a recorder subscribed to the session's browser context
  and checks it when the test ends. A resource the browser could not load
  ("Failed to load resource: ...") is the network's report, not the page's
  JavaScript, and is not counted; a test about a missing resource asserts
  on that itself.

  A test whose page logs an error on purpose names it in a tag, as a
  substring of the message:

      @tag expected_page_errors: ["Email logo conversion failed"]

  Each expected error must then appear, so the tag is an assertion that the
  page reported it, not only a pass for it.
  """

  use GenServer

  alias ExUnit.Callbacks

  @ignored_prefixes ["Failed to load resource"]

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

    {:ok, pid} = GenServer.start(__MODULE__, [conn.context_id, conn.page_id])

    Callbacks.on_exit(fn ->
      errors = GenServer.call(pid, :errors)
      GenServer.stop(pid)
      check!(errors, expected)
    end)

    :ok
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
  def init(guids) do
    Enum.each(guids, &PlaywrightEx.subscribe(&1, pid: self()))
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
