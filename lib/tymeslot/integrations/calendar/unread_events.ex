defmodule Tymeslot.Integrations.Calendar.UnreadEvents do
  @moduledoc """
  Reports what a calendar holds and Tymeslot could not read: a whole event
  (`skipped/4`), or some of the dates of a series or the time zone an event is in
  (`partly_read/4`). Visitors can book the time such an event takes, so two
  people are told:

    * the operator, through `InvalidEventReport`;
    * the host, by a notice on the calendar's card (`verdict/1`), for an event
      that would have blocked its time.

  Neither is told of an event that is over: a calendar keeps its past for
  years, and nothing is left to book over it.

  One such event does not close a host's booking page, nor block time at a
  guess: it may stay in the calendar for years. The host is the one who can
  tell when it takes place.

  ## How long the notice stays

  A sync runs under `tracking/4`, which remembers what it met for the calendar
  it read. A full read replaces what is remembered, so the notice goes with the
  first one that reads everything. A delta names only what changed, so it adds
  to it alone, and a sync that finds the calendar unchanged leaves it as it is.
  The notice therefore neither comes and goes with every sync nor sends
  anything.

  Whoever meets an unread event records it in the calling process, for the
  reasons `InvalidEventReport` gives. Outside `tracking/4` (the live
  availability read) nothing is remembered.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.InvalidEventReport
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.UnreadEventQueries
  alias Tymeslot.Integrations.Shared.StoredReason

  @key {__MODULE__, :met}

  # Results of a read that was applied.
  @applied [:ok, {:error, :booking_checks_outstanding}]

  @max_title_length 80

  @doc """
  Records what `ICalParser` left out of the calendar being synced: the events
  it skipped (`ICalParser.parse_with_skipped/1`), and an empty map for each
  resource it could not read at all. Nothing outside `tracking/4`.
  """
  @spec unparsed(atom(), [map()]) :: :ok
  def unparsed(provider, events) do
    with %{context: context} <- Process.get(@key),
         do: Enum.each(events, &skipped(provider, context, &1, unparsed_reason(&1)))

    :ok
  end

  defp unparsed_reason(event) when event == %{}, do: "no readable calendar data"
  defp unparsed_reason(event), do: ICalParser.skip_reason(event)

  @doc """
  Records `event`, as `ICalParser` reads one, as skipped for `reason`, unless
  it is over.
  """
  @spec skipped(atom(), %{calendar_integration_id: term()}, map(), term()) :: :ok
  def skipped(provider, context, event, reason) do
    if not over?(event) do
      InvalidEventReport.record(provider, context, event[:uid], reason)
      note(event)
    end

    :ok
  end

  @doc """
  Records `event` as read only in part for `reason`: a series shown on some of
  its dates, or an event placed without its time zone.
  """
  @spec partly_read(atom(), %{calendar_integration_id: term()}, map(), term()) :: :ok
  def partly_read(provider, context, event, reason) do
    InvalidEventReport.record_partial(provider, context, event[:uid], reason)
    note(event)
  end

  @doc """
  Runs `fun`, which syncs the calendar `calendar_id` of `integration`, and
  remembers what it recorded once it was applied. `read` is `:full` when `fun`
  reads the whole calendar and `:delta` when it reads what changed.
  """
  @spec tracking(CalendarIntegrationSchema.t(), String.t(), :full | :delta, (-> result)) ::
          result
        when result: term()
  def tracking(integration, calendar_id, read, fun) do
    outer =
      Process.put(@key, %{
        context: %{calendar_integration_id: integration.id},
        all_busy?: integration.all_events_busy == true,
        title: nil
      })

    try do
      result = fun.()
      if result in @applied, do: remember(integration, calendar_id, read, Process.get(@key).title)
      result
    after
      if outer, do: Process.put(@key, outer), else: Process.delete(@key)
    end
  end

  defp remember(_integration, _calendar_id, :delta, nil), do: :ok

  defp remember(integration, calendar_id, :full, nil),
    do: UnreadEventQueries.delete(integration.id, calendar_id)

  defp remember(integration, calendar_id, _read, title),
    do: UnreadEventQueries.put(integration.id, calendar_id, title)

  # One title is kept, of the first event that has one.
  defp note(event) do
    with %{title: title} = met when title in [nil, ""] <- Process.get(@key),
         true <- met.all_busy? or takes_time?(event) do
      Process.put(@key, %{met | title: title(event)})
    end

    :ok
  end

  defp takes_time?(event),
    do: event[:transparency] != "transparent" and event[:status] not in ["CANCELLED", "DECLINED"]

  # With a day's margin for the zone an end was meant in. An event none of
  # whose times can be read may be about to take place.
  defp over?(event) do
    yesterday = Date.add(Clock.utc_today(), -1)

    if Expansion.series?(event) do
      false
    else
      case event[:end_time] || event[:start_time] do
        %DateTime{} = last -> last |> DateTime.to_date() |> Date.before?(yesterday)
        %Date{} = last -> Date.before?(last, yesterday)
        nil -> false
      end
    end
  end

  defp title(event),
    do:
      (event[:summary] || "")
      |> String.replace("\x00", "")
      |> String.trim()
      |> String.slice(0, @max_title_length)

  @doc """
  The verdict of a completed sync of `integration`: `{:completed, notice}`
  while a calendar that blocks times holds events that could not be read, and
  `:ok` otherwise.
  """
  @spec verdict(CalendarIntegrationSchema.t()) :: :ok | {:completed, String.t()}
  def verdict(integration) do
    unread =
      for {calendar_id, title} <- UnreadEventQueries.get(integration.id),
          ReadRefusal.blocks?(integration, calendar_id),
          do: title

    case Enum.sort(unread, :desc) do
      [] -> :ok
      [title | _titles] -> {:completed, message(title)}
    end
  end

  @doc """
  Whether `sync_error` is the notice `verdict/1` gives. The sync that leaves it
  completed, so the connection counts as healthy and the notice is shown on its
  own (`Tymeslot.Workers.SyncHealth`).
  """
  @spec notice?(String.t() | nil) :: boolean()
  def notice?(sync_error) when is_binary(sync_error),
    do: StoredReason.msgid(sync_error) in [unnamed(), named()]

  def notice?(_sync_error), do: false

  defp message(""), do: unnamed()
  defp message(title), do: StoredReason.with_bindings(named(), event: title)

  defp unnamed,
    do:
      dgettext_noop(
        "integrations_calendar",
        "Tymeslot could not read some events or dates in this calendar, so visitors may be able to book those times. Check the events in your calendar app."
      )

  defp named,
    do:
      dgettext_noop(
        "integrations_calendar",
        "Tymeslot could not read some events or dates in this calendar, such as “%{event}”, so visitors may be able to book those times. Check the events in your calendar app."
      )
end
