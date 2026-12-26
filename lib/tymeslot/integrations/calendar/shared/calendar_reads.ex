defmodule Tymeslot.Integrations.Calendar.Shared.CalendarReads do
  @moduledoc """
  Live reads of several calendars of one account while somebody waits for the
  answer: no more at once than the provider serves, and a rate limit that is
  soon over waited out once.

  A read that is still refused, or fails otherwise, is answered as it is. What
  that means for the caller is the caller's to decide: the booking page offers
  no times (`Shared.MultiCalendarFetch`), the free/busy feed falls back on
  what it read last (`Outlook.UncachedCalendars`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Shared.RetryAfterMessage

  @timeout_ms :timer.seconds(30)

  # A visitor waits 8 seconds for a host's calendars
  # (`Tymeslot.Availability.Offer.HostCalendar`). A wait that ends later than
  # this after the reads began leaves no time to read the calendar again.
  @retry_within_ms :timer.seconds(5)

  @typedoc "What became of one calendar's read: its answer, or why its task was stopped."
  @type outcome :: {:ok, term()} | {:exit, term()}

  @doc """
  Reads each of `calendars` with `read`, at most `max_concurrency` at once,
  and returns every one with what became of its read, in the order given.
  """
  @spec each([CalendarEntry.t()], pos_integer(), (CalendarEntry.t() -> term())) ::
          [{outcome(), CalendarEntry.t()}]
  def each(calendars, max_concurrency, read) do
    retry_until = retry_until()

    Tymeslot.TaskSupervisor
    |> Tasks.async_stream_nolink(
      calendars,
      fn calendar -> read_until(fn -> read.(calendar) end, retry_until) end,
      max_concurrency: max_concurrency,
      timeout: @timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.zip(calendars)
  end

  @doc "Runs the one read `read`, as `each/3` runs each of its own."
  @spec once((-> term())) :: term()
  def once(read), do: read_until(read, retry_until())

  defp retry_until, do: System.monotonic_time(:millisecond) + @retry_within_ms

  defp read_until(read, retry_until) do
    answer = read.()

    case short_wait_ms(answer, retry_until) do
      nil ->
        answer

      wait_ms ->
        Logger.info("Calendar read rate limited, trying once more", delay_ms: wait_ms)
        Process.sleep(wait_ms)
        read.()
    end
  end

  # Only a refusal that names its wait is tried again: a provider counts the
  # requests it refuses, so guessing at a wait can prolong the limit.
  defp short_wait_ms({:error, :rate_limited, message}, retry_until) do
    with seconds when is_integer(seconds) <- RetryAfterMessage.parse(message),
         wait_ms = :timer.seconds(seconds),
         true <- System.monotonic_time(:millisecond) + wait_ms <= retry_until do
      wait_ms
    else
      _none_or_too_long -> nil
    end
  end

  defp short_wait_ms(_answer, _retry_until), do: nil
end
