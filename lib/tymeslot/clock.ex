defmodule Tymeslot.Clock do
  @moduledoc """
  Injectable source of "now".

  Time-dependent logic — booking cut-offs, availability windows, expiry checks —
  reads the current time through this module instead of calling
  `DateTime.utc_now/0` directly. That lets tests pin "now" to a fixed instant and
  exercise boundaries (a minute before a cut-off, a DST transition, the stroke of
  midnight) deterministically, rather than racing the wall clock.

  In production `utc_now/0` is exactly `DateTime.utc_now/0`. Tests freeze it with
  `Tymeslot.Test.ClockHelpers` — the override is stored in the calling process's
  dictionary, so it is test-local and safe under `async: true` for any code that
  runs in the test process.

  That includes Oban workers as this suite tests them: `Oban.Testing.perform_job/2`
  and `Oban.drain_queue/1` both run `perform/1` in the calling process, so a job
  sees a clock the test froze. What does defeat a freeze is a genuinely spawned
  process: `Task.Supervisor.async`, which a few workers use as a timeout guard,
  or a job picked up by a live queue. Freeze those flows at the plain module the
  spawned code calls into rather than at the worker (a task follows the test's
  freeze, below; a live queue's job never does).

  A LiveView under `Phoenix.LiveViewTest` is a spawned process too, but one
  that records the test in its `$callers`. In the test suite a process that has
  not frozen its own clock reads the first frozen one along its `$callers`
  (`Tymeslot.ProcessScope.find/2`), so a test can freeze the clock a mounted
  LiveView sees. Production reads only the calling process's dictionary.

  Adoption is incremental: a namespace is "clock-managed" once all of its
  `utc_now`/`utc_today` reads go through here, at which point
  `CredoChecks.ClockUsage` guards it against regressions.
  """

  alias Tymeslot.ProcessScope

  # Process-dictionary key holding a frozen `%DateTime{}`. Production never sets
  # it, so the lookup falls through to the system clock.
  @process_key :"$tymeslot_clock_frozen_at"

  @doc "The process-dictionary key tests use to freeze the clock."
  @spec process_key() :: atom()
  def process_key, do: @process_key

  @doc "Current UTC time — the real system clock unless the process froze it."
  @spec utc_now() :: DateTime.t()
  def utc_now do
    case frozen_at() do
      %DateTime{} = frozen -> frozen
      _not_frozen -> DateTime.utc_now()
    end
  end

  @doc """
  A millisecond reading for measuring how long something took.

  Unfrozen, it is `System.monotonic_time(:millisecond)`, which no change to
  the system time moves. Frozen, it is the frozen instant in Unix
  milliseconds, so a test that moves its freeze moves the reading the same
  distance. Only the difference between two readings means anything.
  """
  @spec monotonic_ms() :: integer()
  def monotonic_ms do
    case frozen_at() do
      %DateTime{} = frozen -> DateTime.to_unix(frozen, :millisecond)
      _not_frozen -> System.monotonic_time(:millisecond)
    end
  end

  @doc "Today's UTC date, derived from `utc_now/0` (so it honours a frozen clock)."
  @spec utc_today() :: Date.t()
  def utc_today, do: DateTime.to_date(utc_now())

  defp frozen_at do
    case ProcessScope.find(@process_key, &frozen/1) do
      {:ok, frozen} -> frozen
      :error -> nil
    end
  end

  defp frozen(%DateTime{} = frozen), do: {:ok, frozen}
  defp frozen(_not_frozen), do: :error
end
