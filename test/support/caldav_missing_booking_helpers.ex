defmodule Tymeslot.CalDAVMissingBookingHelpers do
  @moduledoc """
  A CalDAV account with bookings in it, for the tests of what a sync does with
  a booking whose event is missing from its calendar
  (`Tymeslot.Integrations.Calendar.CalDAV.MissingBookings`).

  The bookings are shaped as real CalDAV ones: linked by `calendar_uid`, with
  no `provider_event_id`.
  """

  use Oban.Testing, repo: Tymeslot.Repo

  import Ecto.Query
  import ExUnit.Assertions
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Req.Test, as: ReqTest
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @booking "booking@test"
  @unselected "/calendars/user/unselected/"

  @doc "The UID of the event of the booking most tests are about."
  @spec booking_uid() :: String.t()
  def booking_uid, do: @booking

  @doc "A calendar in the account, but not among those the integration syncs."
  @spec unselected() :: String.t()
  def unselected, do: @unselected

  @doc """
  A CalDAV integration on `tier`, syncing `path1/0` and `path2/0`.

  Both hold an event that stays, so that one event missing is not a calendar
  emptied, which the deletion breaker refuses.
  """
  @spec integration(pos_integer(), keyword()) :: CalendarIntegrationSchema.t()
  def integration(tier, attrs \\ []) do
    integration =
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            provider: "caldav",
            is_active: true,
            caldav_sync_tier: tier,
            caldav_sync_tokens: %{path1() => "old", path2() => "old"},
            calendar_paths: [path1(), path2()],
            calendar_list: listed([path1(), path2(), @unselected])
          ],
          attrs
        )
      )

    for path <- [path1(), path2()],
        do: insert_confirmed_events(integration, path, ["stays-#{path}"])

    integration
  end

  @doc "The calendar list entries of `paths`."
  @spec listed([String.t()]) :: [map()]
  def listed(paths),
    do: for(path <- paths, do: %{id: path, path: path, selected: path != @unselected})

  @doc "The calendars listed, `path` among them a colleague's."
  @spec with_colleague(String.t()) :: [map()]
  def with_colleague(path \\ @unselected) do
    for entry <- listed([path1(), path2(), @unselected]),
        do: if(entry.id == path, do: Map.put(entry, :owner_name, "Grace"), else: entry)
  end

  @doc "A confirmed booking whose event is cached on `path`."
  @spec booking(struct(), String.t(), String.t(), pos_integer()) :: MeetingSchema.t()
  def booking(integration, path, uid \\ @booking, days_ahead \\ 30) do
    insert_confirmed_events(integration, path, [uid])
    meeting(integration, path, uid, days_ahead)
  end

  @doc "The meeting of `booking/4`, without a cached event."
  @spec meeting(struct(), String.t(), String.t(), pos_integer()) :: MeetingSchema.t()
  def meeting(integration, path, uid, days_ahead) do
    start_time = DateTime.add(DateTime.utc_now(:second), days_ahead, :day)

    insert(:meeting,
      calendar_integration_id: integration.id,
      organizer_user_id: integration.user_id,
      calendar_uid: uid,
      provider_event_id: nil,
      calendar_path: path,
      status: :confirmed,
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour)
    )
  end

  @doc "Answers the sync from `account/1`."
  @spec serve(map()) :: :ok
  def serve(overrides) do
    account = account(overrides)
    ReqTest.stub(:tymeslot_http, &CalDAVAccountStub.serve(&1, account))
  end

  @doc "The account a `CalDAVAccountStub` plays, with `overrides` over the defaults."
  @spec account(map()) :: map()
  def account(overrides) do
    stays =
      for path <- [path1(), path2()], into: %{}, do: {path, [resource(path, "stays-#{path}")]}

    resources =
      Map.merge(stays, Map.get(overrides, :resources, %{}), fn
        _path, _stays, [] -> []
        _path, stays, more -> stays ++ more
      end)

    %{
      calendars: [path1(), path2(), @unselected],
      tokens: %{path1() => "new", path2() => "new"},
      notify: self()
    }
    |> Map.merge(overrides)
    |> Map.put(:resources, resources)
  end

  @doc "A resource holding the event `uid`."
  @spec resource(String.t(), String.t()) :: {String.t(), String.t()}
  def resource(path, uid), do: {"#{path}#{uid}.ics", future_ical(uid)}

  @doc """
  The booking's event under `path`, as a client that moved it leaves it: it need
  not keep the resource's name.

  The start comes from the meeting: read from the clock again, it could fall a
  second later, which the sync rightly reports as a changed time.
  """
  @spec moved_to(String.t(), struct()) :: {String.t(), String.t()}
  def moved_to(path, meeting),
    do: {"#{path}moved.ics", ical_of(%{meeting | calendar_uid: @booking})}

  @doc "The meeting's event as a server holds it."
  @spec ical_of(struct()) :: String.t()
  def ical_of(meeting), do: ical_at(meeting.calendar_uid, meeting.start_time)

  @doc "A delta that reports the booking's event deleted from `path1/0`."
  @spec deleted() :: map()
  def deleted, do: %{deleted: ["#{path1()}#{@booking}.ics"]}

  @doc "Runs the sync as the first run of a job."
  @spec sync(struct(), map()) :: Oban.Worker.result()
  def sync(integration, args \\ %{}) do
    perform_job(
      SyncCalDavCalendarWorker,
      Map.put(args, "calendar_integration_id", integration.id)
    )
  end

  @doc """
  Syncs until the booking of an event gone from the whole account is settled,
  which is the run after the first.
  """
  @spec sync_until_settled(struct()) :: :ok
  def sync_until_settled(integration) do
    assert {:snooze, wait} = sync(integration)
    later(wait)
    assert :ok = sync(integration)
  end

  @doc "Moves the clock on."
  @spec later(integer()) :: :ok
  def later(seconds), do: freeze_clock(DateTime.add(Clock.utc_now(), seconds, :second))

  @doc "The UIDs searched for since the last call, one for each calendar asked."
  @spec searches() :: [String.t()]
  def searches do
    receive do
      {:dav_report, _path, uid} -> [uid | searches()]
    after
      0 -> []
    end
  end

  @doc "The sync tokens stored for the integration."
  @spec tokens(struct()) :: map()
  def tokens(integration), do: Repo.reload!(integration).caldav_sync_tokens

  @doc "Makes every cached event last confirmed `days` ago."
  @spec confirmed_days_ago(struct(), pos_integer()) :: {non_neg_integer(), nil}
  def confirmed_days_ago(integration, days) do
    Repo.update_all(
      from(e in ProviderCalendarEventSchema, where: e.calendar_integration_id == ^integration.id),
      set: [synced_at: DateTime.add(DateTime.utc_now(:microsecond), -days, :day)]
    )
  end

  @doc "Makes the one event recorded missing so for `days`."
  @spec missing_for_days(struct(), pos_integer()) :: {non_neg_integer(), nil}
  def missing_for_days(integration, days) do
    {1, _rows} =
      Repo.update_all(
        from(e in ProviderCalendarEventSchema,
          where: e.calendar_integration_id == ^integration.id and not is_nil(e.missing_since)
        ),
        set: [missing_since: DateTime.add(DateTime.utc_now(:microsecond), -days, :day)]
      )
  end

  @doc "The integration's failed syncs in a row."
  @spec sync_failures(struct()) :: non_neg_integer()
  def sync_failures(integration) do
    Repo.one(
      from h in IntegrationHealthStateSchema,
        where: h.integration_type == :calendar and h.integration_id == ^integration.id,
        select: h.consecutive_sync_failures
    ) || 0
  end

  @doc "The UIDs cached for the integration, in order."
  @spec cached_uids(struct()) :: [String.t()]
  def cached_uids(integration) do
    Repo.all(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        select: e.uid,
        order_by: e.uid
    )
  end

  @doc "The href an event is cached under."
  @spec cached_href(struct(), String.t()) :: String.t() | nil
  def cached_href(integration, uid) do
    Repo.one(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id and e.uid == ^uid,
        select: e.provider_event_id
    )
  end

  @doc "Asserts that the booking is cancelled and its guest told."
  @spec assert_cancelled(struct()) :: true
  def assert_cancelled(meeting) do
    assert %{status: :cancelled, calendar_sync_status: :externally_deleted} =
             Repo.reload!(meeting)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
    )
  end

  @doc "Asserts that the booking stands, in `calendar_path`, and nobody was told."
  @spec assert_kept(struct(), String.t()) :: false
  def assert_kept(meeting, calendar_path) do
    assert %{status: :confirmed, calendar_sync_status: nil, calendar_path: ^calendar_path} =
             Repo.reload!(meeting)

    refute_enqueued(worker: EmailWorker)
  end

  @doc """
  Asserts that the booking stands, in `calendar_path`, and that the one email
  sent tells its host the event is gone.
  """
  @spec assert_kept_and_host_told(struct(), String.t()) :: true
  def assert_kept_and_host_told(meeting, calendar_path) do
    assert %{status: :confirmed, calendar_sync_status: nil, calendar_path: ^calendar_path} =
             Repo.reload!(meeting)

    assert [%{args: args}] = all_enqueued(worker: EmailWorker)

    assert args == %{
             "action" => "send_external_booking_change",
             "meeting_id" => meeting.id,
             "discrepancy" => "deleted"
           }
  end

  @doc "Asserts that each of `paths` was asked for the booking's event."
  @spec assert_searched([String.t()]) :: [term()]
  def assert_searched(paths) do
    for path <- paths, do: assert_received({:dav_report, ^path, @booking})
  end
end
