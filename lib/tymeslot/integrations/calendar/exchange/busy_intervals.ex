defmodule Tymeslot.Integrations.Calendar.Exchange.BusyIntervals do
  @moduledoc """
  The live read behind `Exchange.Provider.read_busy_intervals/2`: one
  mailbox's busy intervals over any range, asked for in slices no longer than
  the server accepts.

  ## The window is read in slices

  One request cannot carry the range a sync reads: the Availability service
  refuses a `TimeWindow` longer than its limit (`@availability_chunk_days`
  below has which, and why it is set where it is). The requested range is therefore
  sliced into consecutive requests that tile it exactly, from the caller's
  start to the caller's end, and their intervals are concatenated in order.
  The window a caller asks for is still the window read, so a caller pairing
  these bounds with a cache query over the same bounds stays consistent.

  The first slice that fails ends the read with its own error term, exactly as
  the single request it replaced did. A partial answer is never returned: half
  a mailbox's busy time is a diary that reads as free for the rest of the
  range, which is the failure the provider is built around.

  Intervals are handed back as the server sent them, with no merging across
  slice boundaries. A busy period spanning one is clipped by the server to
  each side, so it arrives as two adjacent intervals, and two adjacent rows
  block precisely what one row spanning both would: nothing downstream reasons
  about an interval's identity, or about how many of them cover a stretch. An
  exact duplicate, were a server to answer one unclipped on both sides, is
  collapsed on the way into the cache, since `IntervalNormaliser` derives the
  uid from the bounds and the busy type and
  `ProviderCalendarEventQueries.upsert_batch/1` keeps one entry per uid.
  """

  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.FreeBusy
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.RequestWindows

  # The Availability service caps a `GetUserAvailability` `TimeWindow` at its
  # `MaximumQueryIntervalDays` setting and answers anything longer with an
  # error response code rather than truncating it, so one request cannot
  # cover the range a sync reads (`Sync.booking_window/1`). The default
  # is 42 days; Exchange 2010 and later default to 62 and an operator may set
  # either higher. 42 is the conservative floor every supported version
  # accepts, and asking for the lower bound costs only a few more round trips
  # a cycle, where guessing the higher one fails the whole read on any server
  # left at the default.
  #
  # grommunio, the server this provider was verified live against, enforces
  # no cap at all, which is why a single window-wide request passed every
  # test here and would have been refused by the first real Exchange Server
  # it met.
  @availability_chunk_days 42

  @doc "The busy intervals of the mailbox `address` from `from` to `to`."
  @spec fetch(Client.config(), String.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [FreeBusy.interval()]} | {:error, term()}
  def fetch(config, address, from, to) do
    # `reduce_while` rather than a `map` and a `find`: the halt is the point.
    # A slice that fails ends the read where it failed, so a refused window is
    # never answered as an unusually quiet one, and the slices past it are not
    # even requested.
    from
    |> RequestWindows.tile(to, @availability_chunk_days)
    |> Enum.reduce_while({:ok, []}, fn {from, to}, {:ok, acc} ->
      case fetch_slice(config, address, from, to) do
        {:ok, intervals} -> {:cont, {:ok, acc ++ intervals}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp fetch_slice(config, address, from, to) do
    with {:ok, doc} <- Client.call(config, Requests.get_user_availability(address, from, to)) do
      FreeBusy.parse_intervals(doc)
    end
  end
end
