defmodule Tymeslot.Integrations.Calendar.Exchange.DelegatedAvailability do
  @moduledoc """
  The busy time of other people's mailboxes that an Exchange login's
  availability takes in, beside its own (`Exchange.Provider.list_busy_intervals/2`).

  A mailbox is read when one of its calendars in the integration's
  `calendar_list` (an entry with an `owner_address`) is selected and set to
  block (`Selection.blocking?/1`). Like the login's own main calendar, that
  calendar stands for the whole mailbox: `GetUserAvailability` answers for a
  mailbox, not a folder. Each address is read once, however many of its
  calendars are listed, and its intervals carry the id of the first of them
  (`calendar_id`), which `Exchange.IntervalNormaliser` files them under.

  One request per mailbox, never one naming several: `Exchange.FreeBusy`
  reads a response for exactly one mailbox and refuses a document carrying
  more, whose reads would pair one mailbox's response code with every
  mailbox's events.

  A mailbox that cannot be read fails the whole read. The owner chose to
  block that mailbox's busy time, so an answer without it would offer slots
  it should have taken away. A refusal the server answered for the mailbox
  names its address (`DelegatedMailboxes.unreachable/2`); a failure of the
  connection itself (a server error, a timeout, the host's circuit breaker)
  says nothing about the mailbox and is passed on as it is, to be handled as
  the same failure of the login's own read is.
  """

  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.Exchange.BusyIntervals
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Selection

  @max_concurrency 4

  @typedoc "A busy interval of another person's mailbox, tagged with its calendar."
  @type interval :: %{
          start_at: DateTime.t(),
          end_at: DateTime.t(),
          busy_type: atom(),
          calendar_id: String.t()
        }

  @doc """
  The busy intervals of every mailbox `config`'s blocking calendars belong to,
  other than the login's own, from `from` to `to`. `{:ok, []}` when none
  blocks.
  """
  @spec fetch(ClientConfig.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [interval()]}
          | {:error, term()}
  def fetch(%ClientConfig{calendar_list: calendar_list} = config, from, to) do
    calendar_list
    |> mailboxes()
    |> read(config, from, to)
  end

  defp mailboxes(calendar_list) do
    calendar_list
    |> Selection.blocking_calendars()
    |> Enum.reject(&(&1.owner_address in [nil, ""]))
    |> Enum.uniq_by(&String.downcase(&1.owner_address))
  end

  defp read([], _config, _from, _to), do: {:ok, []}

  # No task timeout, as the login's own read runs under none. `Exchange.Client`
  # sets only a `receive_timeout`, which bounds the wait for each chunk of a
  # response rather than a request as a whole, so no figure here could be
  # derived from it, and a bound on the task would cut short a slow read that
  # is still progressing. The tasks are linked, so one that crashes takes the
  # read down with it, exactly as a crash in the login's own read does.
  # Halting on the first error shuts down the reads still running.
  defp read(calendars, config, from, to) do
    calendars
    |> Tasks.async_stream(&read_one(config, &1, from, to),
      max_concurrency: @max_concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, intervals}}, {:ok, acc} -> {:cont, {:ok, acc ++ intervals}}
      {:ok, {:error, _reason} = error}, _acc -> {:halt, error}
    end)
  end

  defp read_one(config, %CalendarEntry{id: calendar_id, owner_address: address}, from, to) do
    case BusyIntervals.fetch(config, address, from, to) do
      {:ok, intervals} -> {:ok, Enum.map(intervals, &Map.put(&1, :calendar_id, calendar_id))}
      {:error, reason} -> {:error, DelegatedMailboxes.unreachable(address, reason)}
    end
  end
end
