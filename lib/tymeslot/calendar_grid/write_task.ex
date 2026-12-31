defmodule Tymeslot.CalendarGrid.WriteTask do
  @moduledoc """
  Runs one calendar write of an organiser in a supervised task and sends
  `{tag, result}` to the process that started it (a calendar's LiveView)
  once it returns. Should that be gone by then, a failure is told on another
  page the organiser has open (`Tymeslot.CalendarGrid.WriteReports`).

  A `{tag, ref}` tag sends `{tag, ref, result}` instead, for a caller with
  several writes of one kind in flight at once (the calendar's creates,
  one per draft).

  If the write raises, throws or exits, `{tag, crash_result}` is sent
  instead, so the handler for `tag` still hears back and an optimistic
  change on screen is never left standing without an answer.

  With `report_to_guardian: true`, `{tag, result}` goes first to the
  LiveView's `Tymeslot.CalendarGrid.WriteGuardian`, looked up once the write
  returns, which finishes the queued writes should the LiveView, or its
  calendar, be gone by then.
  """

  require Logger

  alias Tymeslot.CalendarGrid.WriteGuardian
  alias Tymeslot.CalendarGrid.WriteReports
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks

  @doc "Starts `fun`, a write to a calendar of `user_id`; see the module's documentation."
  @spec start(pos_integer(), atom() | {atom(), term()}, (-> term()), term(), keyword()) :: :ok
  def start(user_id, tag, fun, crash_result, opts \\ [])
      when (is_atom(tag) or (is_tuple(tag) and tuple_size(tag) == 2)) and is_function(fun, 0) do
    owner = self()
    report_to_guardian? = Keyword.get(opts, :report_to_guardian, false)

    {:ok, _pid} =
      Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
        message = message(tag, run_guarded(tag, fun, crash_result))

        if report_to_guardian?,
          do: WriteGuardian.report(owner, user_id, message),
          else: WriteReports.deliver(owner, user_id, message)
      end)

    :ok
  end

  defp message({tag, ref}, result), do: {tag, ref, result}
  defp message(tag, result), do: {tag, result}

  defp run_guarded(tag, fun, crash_result) do
    fun.()
  catch
    kind, reason ->
      Logger.error("Calendar grid task crashed",
        task: task_name(tag),
        kind: kind,
        error: LogFormat.reason(reason),
        stacktrace: LogFormat.stacktrace(__STACKTRACE__)
      )

      crash_result
  end

  # The log names the kind of write; the ref is client data and stays out.
  defp task_name({tag, _ref}), do: tag
  defp task_name(tag), do: tag
end
