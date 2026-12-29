defmodule Tymeslot.CalendarGrid.WriteReports do
  @moduledoc """
  Tells the organiser how a calendar write ended, also once the LiveView
  that started it is gone.

  A write outlives its LiveView: the calendar shows a change at once and
  writes it in the background, and the organiser may open another page,
  reload or close the tab meanwhile. A write that then lands as asked only
  lacks its confirmation. One that fails leaves them believing in an event
  their calendar does not have, and one that lands may still leave them
  something to do: delete the original of a moved event that could not be
  removed, or reconnect a calendar. Such a result goes to another of their
  pages instead, as `{:calendar_write_report, message}`.

  A delete runs in a job, which has no LiveView to answer
  (`Tymeslot.CalendarGrid.ScheduledDelete`). The LiveView that scheduled it
  claims it with `claim/2`, and `report/3` tells that one while it is there,
  whichever page it shows by then.

  Every dashboard LiveView announces itself with `listen/1`. The result goes
  to one of them, the one opened last: that is the page the organiser went
  on to, and with several tabs open it is still told once.

  Between two pages there is none for a moment, so a result that finds no
  page open waits half a minute for one. An organiser who has left for
  longer is not told; the result is logged.

  A LiveView whose connection dropped, rather than closed, stays alive until
  the socket times out, up to a minute later. A result arriving in between
  goes to it, and so to nobody.

  Pages are looked up on this node only. A page the organiser went on to by
  live navigation shares the connection, and so the node, of the one before.
  """

  require Logger

  alias Tymeslot.Infrastructure.Tasks

  @registry Tymeslot.CalendarGrid.WriteReportsRegistry

  # How long a result to tell waits for a page to tell, and how often it looks.
  @wait_ms 30_000
  @retry_ms 250

  @typedoc "A write's result as sent to the LiveView that started it."
  @type message :: {atom(), term()} | {atom(), term(), term()}

  @doc "The name of the Registry the organiser's open pages register in."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc """
  Makes the calling LiveView one that `user_id`'s writes can be told on: it
  receives `{:calendar_write_report, message}`, where `message` is the result
  as the calendar would have received it.
  """
  @spec listen(pos_integer()) :: :ok
  def listen(user_id) do
    {:ok, _registry} =
      Registry.register(@registry, user_id, System.unique_integer([:monotonic]))

    :ok
  end

  @doc """
  Makes the calling LiveView the one that `user_id`'s write `ref` is told on
  while it is there (see `report/3`).
  """
  @spec claim(pos_integer(), term()) :: :ok
  def claim(user_id, ref) do
    {:ok, _registry} = Registry.register(@registry, {user_id, ref}, nil)
    :ok
  end

  @doc """
  Tells how `user_id`'s write `ref` ended, for a write made outside any
  LiveView: a `message` that needs telling goes, as a report, to the LiveView
  that claimed `ref`, or else to the page opened last. Returns at once; the
  wait for a page to open is a task of its own.
  """
  @spec report(pos_integer(), term(), message()) :: :ok
  def report(user_id, ref, message) do
    if needs_telling?(message) do
      case last_opened({user_id, ref}) || last_opened(user_id) do
        nil ->
          _started =
            Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
              tell_open_page(user_id, message, @wait_ms)
            end)

          :ok

        page ->
          tell(page, message)
      end
    else
      :ok
    end
  end

  @doc """
  Sends a write's result `message` to `owner`, the LiveView that started it.
  Should that be gone by now, a failure (`{:error, _}`), or a success that
  leaves the organiser something to do, goes to the page `user_id` opened last
  instead, and anything else to nobody.

  May wait for a page to open, so it is called from the write's own task.
  """
  @spec deliver(pid(), pos_integer(), message()) :: :ok
  def deliver(owner, user_id, message) do
    cond do
      Process.alive?(owner) ->
        send(owner, message)
        :ok

      needs_telling?(message) ->
        tell_open_page(user_id, message, @wait_ms)

      true ->
        :ok
    end
  end

  defp needs_telling?({_tag, {:error, _reason}}), do: true
  defp needs_telling?({_tag, _ref, {:error, _reason}}), do: true

  defp needs_telling?({:event_move_result, {:ok, moved}}),
    do: moved[:source] in [:left_behind, :unknown]

  defp needs_telling?({:calendar_create_result, _ref, {:ok, %{} = created}}),
    do: is_binary(created[:warning]) or created[:reauth_required] == true

  defp needs_telling?({:calendar_delete_outcome, outcome, _notify?}), do: outcome != :deleted

  defp needs_telling?(_message), do: false

  defp tell_open_page(user_id, message, wait_ms) do
    case last_opened(user_id) do
      nil when wait_ms > 0 ->
        Process.sleep(@retry_ms)
        tell_open_page(user_id, message, wait_ms - @retry_ms)

      nil ->
        Logger.warning("No page open to tell how a calendar write ended",
          user_id: user_id,
          task: elem(message, 0)
        )

      page ->
        tell(page, message)
    end
  end

  defp tell(page, message) do
    send(page, {:calendar_write_report, message})
    :ok
  end

  # The Registry drops a page shortly after it has gone, not at once.
  defp last_opened(key) do
    @registry
    |> Registry.lookup(key)
    |> Enum.filter(fn {pid, _opened} -> Process.alive?(pid) end)
    |> Enum.max_by(fn {_pid, opened} -> opened end, fn -> {nil, nil} end)
    |> elem(0)
  end
end
