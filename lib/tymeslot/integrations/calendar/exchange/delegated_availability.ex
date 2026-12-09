defmodule Tymeslot.Integrations.Calendar.Exchange.DelegatedAvailability do
  @moduledoc """
  The busy time of other people's mailboxes that an Exchange login's
  availability takes in, beside its own (`Exchange.Provider.list_busy_intervals/2`).

  A mailbox is read when one of its calendars in the integration's
  `calendar_list` (an entry with an `owner_address`) is selected and set to
  block (`Selection.blocking?/1`). Like the login's own main calendar, that
  calendar stands for the whole mailbox: `GetUserAvailability` answers for a
  mailbox, not a folder. Each address is read once, however many of its
  calendars are listed.

  One request per mailbox, never one naming several: `Exchange.FreeBusy`
  reads a response for exactly one mailbox and refuses a document carrying
  more, whose reads would pair one mailbox's response code with every
  mailbox's events.

  A mailbox that cannot be read fails the whole read, with an error naming its
  address (`DelegatedMailboxes.unreachable/2`). The owner chose to block that
  mailbox's busy time, so an answer without it would offer slots it should
  have taken away. A refusal by the host's circuit breaker is passed on as it
  is: it says nothing about the mailbox, and the sync handles it on its own.
  """

  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.Exchange.BusyIntervals
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.FreeBusy
  alias Tymeslot.Integrations.Calendar.Selection

  @max_concurrency 4

  @doc """
  The busy intervals of every mailbox `config`'s blocking calendars belong to,
  other than the login's own, from `from` to `to`. `{:ok, []}` when none
  blocks.
  """
  @spec fetch(ClientConfig.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [FreeBusy.interval()]}
          | {:error, :circuit_open | {:delegated_mailbox_unreachable, String.t(), term()}}
  def fetch(%ClientConfig{calendar_list: calendar_list} = config, from, to) do
    calendar_list
    |> addresses()
    |> read(config, from, to)
  end

  defp addresses(calendar_list) do
    calendar_list
    |> Selection.blocking_calendars()
    |> Enum.map(& &1.owner_address)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp read([], _config, _from, _to), do: {:ok, []}

  # No task timeout: each mailbox is read in several sliced requests, every
  # one of them bounded by the client's own request timeout, so a bound on the
  # whole task would only cut short a slow read that is still progressing.
  # The tasks are linked, so one that crashes takes the read down with it,
  # exactly as a crash in the login's own read does. Halting on the first
  # error shuts down the reads still running.
  defp read(addresses, config, from, to) do
    addresses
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

  defp read_one(config, address, from, to) do
    case BusyIntervals.fetch(config, address, from, to) do
      {:ok, _intervals} = ok -> ok
      {:error, :circuit_open} = error -> error
      {:error, reason} -> {:error, DelegatedMailboxes.unreachable(address, reason)}
    end
  end
end
