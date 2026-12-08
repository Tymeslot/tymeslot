defmodule Tymeslot.Integrations.Calendar.Exchange.BusyIntervals do
  @moduledoc """
  The live read behind `Exchange.Provider.list_busy_intervals/2`: one
  mailbox's busy intervals over any range, asked for in slices no longer than
  the server accepts.
  """

  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.FreeBusy
  alias Tymeslot.Integrations.Calendar.Exchange.Requests

  # The Availability service caps a `GetUserAvailability` `TimeWindow` at its
  # `MaximumQueryIntervalDays` setting and answers anything longer with an
  # error response code rather than truncating it, so one request cannot
  # cover the sync window (`ProviderConfig`, 365 days each way). The default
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
    |> slices(to)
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

  # Half-open slices: each one ends where the next begins, so the set tiles
  # the caller's range exactly, and no stretch of it is asked for twice.
  #
  # A range that is empty or inverted is handed on as the single request it
  # has always been rather than silently answered `{:ok, []}`. Nothing here
  # asks for one, and a success carrying no intervals is the answer this
  # provider must never invent; let the server say what it makes of it.
  defp slices(from, to) do
    if DateTime.compare(from, to) == :lt do
      from
      |> Stream.iterate(&DateTime.add(&1, @availability_chunk_days, :day))
      |> Stream.take_while(&(DateTime.compare(&1, to) == :lt))
      |> Enum.map(&{&1, slice_end(&1, to)})
    else
      [{from, to}]
    end
  end

  defp slice_end(from, to) do
    Enum.min([DateTime.add(from, @availability_chunk_days, :day), to], DateTime)
  end
end
