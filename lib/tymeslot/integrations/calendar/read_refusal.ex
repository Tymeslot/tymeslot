defmodule Tymeslot.Integrations.Calendar.ReadRefusal do
  @moduledoc """
  A calendar whose provider (a CalDAV server, Google or Microsoft) will not let
  Tymeslot read it, while the account's other calendars sync: usually one whose
  owner stopped sharing it. Exchange has none, as the booking page goes by the
  last known events of a mailbox that refuses.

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

  A calendar bookings are written to is recorded like any other, unless its
  refusal has the sync flag the integration for reconnection, which tells the
  host already: Google's default booking calendar, the default calendar of an
  Outlook account, and on CalDAV each one. Such a calendar always blocks
  (`Calendar.Blocking`), so its host has to move the bookings before they can
  stop it blocking, which the email and the calendar's card say.
  """

  # A guest's page asks whether a calendar closes it, never which: only its host
  # is shown the name.
  use TymeslotWeb.Gettext.Audience, :host

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Integrations.Calendar.ReadRefusalQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils

  require Logger

  @type integration :: CalendarIntegrationSchema.t()

  @doc """
  Brings the record in step with what a sync of `integration` learnt of its
  calendars, however that sync ended. A refusal recorded stands while the
  provider says nothing about its calendar, whatever else it refuses: two
  calendars taking turns in the record would each be emailed about again. A
  record or email that fails is left for the next sync.
  """
  @spec settle(integration(), Reads.t()) :: :ok
  def settle(%CalendarIntegrationSchema{} = integration, %Reads{} = reads) do
    cond do
      recorded_among(integration, reads.unanswered) -> :ok
      closing = closing(integration, reads.refused) -> record(integration, closing)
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

  @doc "Whether `calendar_id` is the calendar recorded as refused on `integration`."
  @spec recorded?(integration(), String.t()) :: boolean()
  def recorded?(%{reads_refused_calendar_id: nil}, _calendar_id), do: false

  def recorded?(%{reads_refused_calendar_id: recorded}, calendar_id),
    do: UriUtils.uri_safe_match?(calendar_id, recorded)

  defp recorded_among(integration, calendar_ids),
    do:
      if(Enum.any?(calendar_ids, &recorded?(integration, &1)),
        do: integration.reads_refused_calendar_id
      )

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
      Logger.error("Failed to record a calendar its provider will not let be read",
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

  @doc """
  The name `integration` lists `calendar_id` under, with its owner's when it is
  somebody else's, or the id itself.
  """
  @spec calendar_name(integration(), String.t()) :: String.t()
  def calendar_name(integration, calendar_id) do
    case entry(integration, calendar_id) do
      %CalendarEntry{name: name} = named when is_binary(name) and name != "" ->
        DisplayHelpers.extract_calendar_display_name(named)

      _unnamed_or_unlisted ->
        calendar_id
    end
  end

  defp entry(integration, calendar_id) do
    Enum.find(
      integration.calendar_list || [],
      &UriUtils.uri_safe_match?(&1.path || &1.id, calendar_id)
    )
  end
end
