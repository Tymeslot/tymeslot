defmodule Tymeslot.Integrations.Calendar.ReadRefusal do
  @moduledoc """
  A calendar whose CalDAV server will not let Tymeslot read it, while the
  account's other calendars sync: usually one whose owner stopped sharing it.

  The connection works, so nothing is flagged for reconnection. But when the
  calendar blocks times, the booking page cannot tell when the host is busy and
  offers none (`Runtime.EventFetcher`). The calendar is then recorded in
  `reads_refused_calendar_id`, which `Calendar.booking_page_health/1` reports,
  and its host is emailed.

  One email per refusal: every sync that meets one its host has not been told
  of (`reads_refused_told_at`) sees to it that the email is scheduled, and the
  email records that it went out. The email waits long enough for the syncs in
  between to end a refusal that was only a moment's, and is dropped if one did
  (`closes_page?/2`). The scheduler sends one a day at most for a calendar, so
  the email about a second refusal within the day is scheduled by the first
  sync after it, if the refusal lasts that long. A refusal ends with a sync
  that read the calendar or found it no longer blocking, whatever became of
  the account's other calendars in it.

  A calendar bookings are written to is not recorded here: its host has to
  choose another, so the integration is flagged for reconnection.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync.Reads
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ReadRefusalQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils

  require Logger

  @type integration :: CalendarIntegrationSchema.t()

  @doc """
  Brings the record in step with what a sync of `integration` learnt of its
  calendars, however that sync ended. A refusal recorded stands while the
  server says nothing about its calendar. A record or email that fails is left
  for the next sync.
  """
  @spec settle(integration(), Reads.t()) :: :ok
  def settle(%CalendarIntegrationSchema{} = integration, %Reads{} = reads) do
    cond do
      closing = closing(integration, reads.refused) -> record(integration, closing)
      recorded_among(integration, reads.unanswered) -> :ok
      true -> ReadRefusalQueries.clear(integration.id)
    end
  end

  @doc """
  Of the `refused` calendars, the one to tell the host of: the one recorded,
  while it is among them, or else the first that blocks times. Nil when none
  blocks.
  """
  @spec closing(integration(), [String.t()]) :: String.t() | nil
  def closing(integration, refused) do
    blocking = Enum.filter(refused, &blocks?(integration, &1))
    recorded_among(integration, blocking) || List.first(blocking)
  end

  defp recorded_among(%{reads_refused_calendar_id: nil}, _paths), do: nil

  defp recorded_among(%{reads_refused_calendar_id: recorded}, paths),
    do: if(Enum.any?(paths, &UriUtils.uri_safe_match?(&1, recorded)), do: recorded)

  defp record(%{id: id, user_id: user_id}, calendar_id) do
    recorded =
      Repo.transaction(fn ->
        with :untold <- ReadRefusalQueries.record(id, calendar_id),
             {:error, reason} <-
               EmailScheduler.schedule_calendar_unreadable_notification(user_id, id, calendar_id) do
          Repo.rollback(reason)
        end
      end)

    with {:error, reason} <- recorded do
      Logger.error("Failed to record a calendar its server will not let be read",
        calendar_integration_id: id,
        error: LogFormat.reason(reason)
      )
    end

    :ok
  end

  @doc """
  Records that the host was told of the refusal of `calendar_id`, or cannot
  be, as their address takes no mail. No sync schedules the email again.
  """
  @spec told(integration(), String.t()) :: :ok
  def told(%CalendarIntegrationSchema{id: id}, calendar_id),
    do: ReadRefusalQueries.mark_told(id, calendar_id, Clock.utc_now())

  @doc """
  Whether `calendar_id` takes times off the booking page. An integration
  connected before calendars could be chosen lists none, and all of its
  calendars do.
  """
  @spec blocks?(integration(), String.t()) :: boolean()
  def blocks?(%{calendar_list: [_first | _rest]} = integration, calendar_id) do
    case entry(integration, calendar_id) do
      nil -> false
      entry -> Selection.blocking?(entry)
    end
  end

  def blocks?(_integration, _calendar_id), do: true

  @doc """
  Whether the refusal of `calendar_id` is still recorded on `integration`,
  which is switched on, and that calendar still blocks times.
  """
  @spec closes_page?(integration(), String.t()) :: boolean()
  def closes_page?(integration, calendar_id) do
    integration.is_active and integration.reads_refused_calendar_id == calendar_id and
      blocks?(integration, calendar_id)
  end

  @doc """
  The name of the calendar that closes the booking page, or nil when none of
  `integration` does. Its host may have changed what it blocks since the sync
  that recorded it, which ends it here at once.
  """
  @spec closing_calendar(integration()) :: String.t() | nil
  def closing_calendar(%{reads_refused_calendar_id: nil}), do: nil

  def closing_calendar(%{reads_refused_calendar_id: calendar_id} = integration) do
    if closes_page?(integration, calendar_id), do: calendar_name(integration, calendar_id)
  end

  @doc "The name `integration` lists `calendar_id` under, or the id itself."
  @spec calendar_name(integration(), String.t()) :: String.t()
  def calendar_name(integration, calendar_id) do
    case entry(integration, calendar_id) do
      %CalendarEntry{name: name} when is_binary(name) and name != "" -> name
      _unnamed_or_unlisted -> calendar_id
    end
  end

  defp entry(integration, calendar_id) do
    Enum.find(
      integration.calendar_list || [],
      &UriUtils.uri_safe_match?(&1.path || &1.id, calendar_id)
    )
  end
end
