defmodule Tymeslot.Integrations.Calendar.LargeReads do
  @moduledoc """
  Has the calendars that cost most to read, read one at a time on each node.

  Reading a calendar holds it as events, then as an event for every occurrence
  of its series and as the rows to be written, at many times its own size.
  What one calendar may take is bounded; several at once would still add up,
  and one account can hold many. Those that cost little are not held up: any
  number of them at once is no matter.

  Only the work on a calendar belongs in here. Fetching it depends on someone
  else's server, and writing it on the database, and either could keep every
  other large calendar waiting.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Shared.Lock

  @large_document_bytes 1_000_000
  @many_series 20

  @slot {:ical_parser, :large_document}
  @wait_ms 30_000

  @doc """
  Runs `fun`, which reads `content`: a document, or the events parsed from one
  or more. Large content waits until no other is being read, and is `{:error,
  :busy}` when its turn has not come after #{div(@wait_ms, 1_000)} seconds. Large is a document of
  more than #{div(@large_document_bytes, 1_000_000)} MB, and events with more than #{@many_series} series among them.

  A read within a read, in the same process, is part of it and does not wait.
  """
  @spec run(binary() | [map()], (-> result)) :: result | {:error, :busy} when result: any()
  def run(content, fun) when is_function(fun, 0) do
    if Process.get(__MODULE__) || not large?(content),
      do: fun.(),
      else: Lock.with_slot(@slot, wait_ms(), fn -> hold(fun) end)
  end

  # Collects what the read left behind before the next one starts: the process
  # goes on to write the result, holding whatever it has not given up.
  defp hold(fun) do
    Process.put(__MODULE__, true)
    result = fun.()
    :erlang.garbage_collect()
    result
  after
    Process.delete(__MODULE__)
  end

  defp large?(document) when is_binary(document), do: byte_size(document) > @large_document_bytes

  defp large?(events) when is_list(events) do
    events
    |> Stream.filter(&Expansion.series?/1)
    |> Stream.drop(@many_series)
    |> Enum.any?()
  end

  defp wait_ms, do: AppEnv.get_env(:tymeslot, :ical_large_document_wait_ms, @wait_ms)
end
