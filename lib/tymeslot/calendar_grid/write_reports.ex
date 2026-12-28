defmodule Tymeslot.CalendarGrid.WriteReports do
  @moduledoc """
  Tells the organiser how a calendar write ended, also once the LiveView
  that started it is gone.

  A write outlives its LiveView: the calendar shows a change at once and
  writes it in the background, and the organiser may open another page,
  reload or close the tab meanwhile. A write that then lands only lacks its
  confirmation, but one that fails leaves them believing in an event their
  calendar does not have, so its result goes to another of their pages
  instead, as `{:calendar_write_failed, message}`.

  Every dashboard LiveView announces itself with `listen/1`. The result goes
  to one of them, the one opened last: that is the page the organiser went
  on to, and with several tabs open the failure is still told once.

  Between two pages there is none for a moment, so a result that finds no
  page open waits half a minute for one. An organiser who has left for
  longer is not told; the failure is logged.

  Pages are looked up on this node only. A page the organiser went on to by
  live navigation shares the connection, and so the node, of the one before.
  """

  require Logger

  @registry Tymeslot.CalendarGrid.WriteReportsRegistry

  # How long a failed result waits for a page to tell, and how often it looks.
  @wait_ms 30_000
  @retry_ms 250

  @typedoc "A write's result as sent to the LiveView that started it."
  @type message :: {atom(), term()} | {atom(), term(), term()}

  @doc "The name of the Registry the organiser's open pages register in."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc """
  Makes the calling LiveView one that `user_id`'s failed writes can be told
  on: it receives `{:calendar_write_failed, message}`, where `message` is the
  result as the calendar would have received it.
  """
  @spec listen(pos_integer()) :: :ok
  def listen(user_id) do
    {:ok, _registry} =
      Registry.register(@registry, user_id, System.unique_integer([:monotonic]))

    :ok
  end

  @doc """
  Sends a write's result `message` to `owner`, the LiveView that started it.
  Should that be gone by now, a failure (`{:error, _}`) goes to the page
  `user_id` opened last instead, and anything else to nobody.

  May wait for a page to open, so it is called from the write's own task.
  """
  @spec deliver(pid(), pos_integer(), message()) :: :ok
  def deliver(owner, user_id, message) do
    cond do
      Process.alive?(owner) ->
        send(owner, message)
        :ok

      failed?(message) ->
        tell_open_page(user_id, message, @wait_ms)

      true ->
        :ok
    end
  end

  defp failed?({_tag, {:error, _reason}}), do: true
  defp failed?({_tag, _ref, {:error, _reason}}), do: true
  defp failed?(_message), do: false

  defp tell_open_page(user_id, message, wait_ms) do
    case last_opened(user_id) do
      nil when wait_ms > 0 ->
        Process.sleep(@retry_ms)
        tell_open_page(user_id, message, wait_ms - @retry_ms)

      nil ->
        Logger.warning("Calendar write failed with no page open to say so",
          user_id: user_id,
          task: elem(message, 0)
        )

      page ->
        send(page, {:calendar_write_failed, message})
        :ok
    end
  end

  # The Registry drops a page shortly after it has gone, not at once.
  defp last_opened(user_id) do
    @registry
    |> Registry.lookup(user_id)
    |> Enum.filter(fn {pid, _opened} -> Process.alive?(pid) end)
    |> Enum.max_by(fn {_pid, opened} -> opened end, fn -> {nil, nil} end)
    |> elem(0)
  end
end
