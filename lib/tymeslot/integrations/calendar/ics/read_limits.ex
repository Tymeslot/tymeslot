defmodule Tymeslot.Integrations.Calendar.Ics.ReadLimits do
  @moduledoc """
  The time and memory that reading one subscribed feed may take, whether to sync
  it or to test the connection: a feed is a file from anywhere, and what it costs
  to read is not known until it is done.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Tasks

  # What reading one feed may hold in memory, a backstop for whatever the limits
  # on a feed's size, lines, dates and occurrences let through. An ordinary feed
  # at the 10 MB limit needs about 250 MB, and one of the shortest events there
  # are, or with as many occurrences as it may have, about half of this.
  @max_heap_bytes 2_147_483_648

  # How long one run may take, the fetch and the wait for other large calendars
  # included. A sync holds a slot of the queue that also writes bookings to
  # calendars. Those two are bounded at three minutes, and reading and writing
  # the largest feed accepted takes well under one.
  @max_run_ms :timer.minutes(10)

  @doc """
  Runs `fun`, which reads a feed, in a process of its own and returns `{:ok,
  result}`, or `{:error, :took_too_long}` or `{:error, :too_large}` when it was
  stopped at the limit on its time or its memory.
  """
  @spec run((-> result)) :: {:ok, result} | {:error, :took_too_long | :too_large}
        when result: term()
  def run(fun) when is_function(fun, 0) do
    case Tasks.run_within_heap(Tymeslot.TaskSupervisor, max_heap_bytes(), fun,
           timeout: max_run_ms()
         ) do
      {:ok, result} -> {:ok, result}
      {:error, :timeout} -> {:error, :took_too_long}
      {:error, :out_of_memory} -> {:error, :too_large}
    end
  end

  defp max_run_ms, do: AppEnv.get_env(:tymeslot, :ics_feed_max_run_ms, @max_run_ms)

  defp max_heap_bytes,
    do: AppEnv.get_env(:tymeslot, :ics_feed_max_heap_bytes, @max_heap_bytes)
end
