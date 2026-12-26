defmodule Tymeslot.Bookings.GoogleReconnectedAccountTest do
  @moduledoc """
  A Google integration that never recorded which account it is connected to,
  reconnected. Nothing says whether that is still the same account, so what was
  seen in the old one is forgotten: a booking whose event the account now
  connected never held is not taken for one whose event was deleted.

  Google is simulated over the HTTP client (`Tymeslot.Test.FakeGoogleCalendar`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.Google.UnlistedBookings
  alias Tymeslot.Repo
  alias Tymeslot.Test.FakeGoogleCalendar
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.CheckGoogleBookingWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    google = FakeGoogleCalendar.start()
    %{user: user} = create_always_bookable_profile()

    integration =
      user
      |> FakeGoogleCalendar.integration()
      |> Changeset.change(
        default_booking_calendar_id: "primary",
        provider_account_id: nil,
        google_channel_id: "channel",
        google_channel_expires_at: DateTime.add(DateTime.utc_now(:second), 5, :day)
      )
      |> Repo.update!()

    %{google: google, integration: integration, meeting: booked(integration, user)}
  end

  for path <- ["primary", nil] do
    test "a booking in #{inspect(path)} stands when another account is connected", ctx do
      ctx.meeting |> Changeset.change(calendar_path: unquote(path)) |> Repo.update!()

      FakeGoogleCalendar.switch_account(ctx.google)
      reconnect(ctx.integration, "another-account")
      assert :ok = sync(ctx.integration)
      assert :ok = sync(ctx.integration)

      refute_enqueued(worker: CheckGoogleBookingWorker)
      refute_enqueued(worker: EmailWorker)
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
    end
  end

  test "a booking is cancelled when its event is deleted after the same account is reconnected",
       ctx do
    reconnect(ctx.integration, "same-account")
    assert :ok = sync(ctx.integration)

    # Told by no delta, the deletion only counts for an event a sync has seen.
    FakeGoogleCalendar.delete(ctx.google, "primary", ctx.meeting.provider_event_id)
    FakeGoogleCalendar.expire_sync_token(ctx.google)
    assert :ok = sync(ctx.integration)

    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    assert :ok = perform_job(CheckGoogleBookingWorker, job.args)
    assert Repo.reload!(ctx.meeting).status == :cancelled
  end

  test "the sync starts afresh in the account connected", ctx do
    {:ok, before} = CalendarIntegrationQueries.get(ctx.integration.id)
    reconnect(ctx.integration, "another-account")

    reconnected = Repo.reload!(ctx.integration)
    assert reconnected.google_sync_token == nil
    refute DateTime.after?(reconnected.google_channel_expires_at, DateTime.utc_now())

    # A sync that was reading the old account when the new one was connected.
    :ok = CalendarIntegrationQueries.put_google_sync_token(before, "of-the-old-account")
    assert Repo.reload!(ctx.integration).google_sync_token == nil
  end

  test "a booking stands when the listing of the old account ends after the reconnect", ctx do
    {:ok, before} = CalendarIntegrationQueries.get(ctx.integration.id)
    started_at = DateTime.utc_now(:microsecond)
    assert :ok = sync(ctx.integration)

    FakeGoogleCalendar.switch_account(ctx.google)
    reconnect(ctx.integration, "another-account")
    assert :ok = UnlistedBookings.check(before, started_at)

    assert_not_missed(ctx)
  end

  test "a booking elsewhere stands when the old account answers for it after the reconnect",
       ctx do
    {_booking_calendar, other_calendar} = FakeGoogleCalendar.calendars()
    [{"primary", event}] = FakeGoogleCalendar.live_events(ctx.google)
    FakeGoogleCalendar.restore(ctx.google, other_calendar, event)
    FakeGoogleCalendar.delete(ctx.google, "primary", ctx.meeting.provider_event_id)

    ctx.meeting
    |> Changeset.change(calendar_path: other_calendar, seen_calendar_event_id: nil)
    |> Repo.update!()

    FakeGoogleCalendar.after_lookup(ctx.google, other_calendar, fn ->
      reconnect(ctx.integration, "another-account")
    end)

    sync(ctx.integration)
    assert Repo.reload!(ctx.integration).provider_account_id == "another-account"

    FakeGoogleCalendar.switch_account(ctx.google)
    assert_not_missed(ctx)
  end

  test "a sign-in that names no account is refused and changes nothing", ctx do
    integration = Repo.reload!(ctx.integration)
    meeting = Repo.reload!(ctx.meeting)
    FakeGoogleCalendar.switch_account(ctx.google)

    assert {:error, "Could not verify your account identity." <> _rest} =
             sign_in(ctx.integration, nil)

    # The tokens and the sync position included.
    assert Repo.reload!(ctx.integration) == integration
    assert Repo.reload!(ctx.meeting) == meeting
  end

  test "a reconnect of an integration that has recorded its account forgets nothing", ctx do
    ctx.integration |> Changeset.change(provider_account_id: "same-account") |> Repo.update!()
    reconnect(ctx.integration, "same-account")

    assert Repo.reload!(ctx.integration).google_sync_token == "valid-token"
    meeting = Repo.reload!(ctx.meeting)
    assert meeting.seen_calendar_event_id == meeting.provider_event_id
  end

  # The account now connected lacks the event, and has never been seen to hold it.
  defp assert_not_missed(ctx) do
    assert Repo.reload!(ctx.meeting).seen_calendar_event_id == nil
    assert :ok = sync(ctx.integration)
    assert :ok = sync(ctx.integration)

    # Each sync asks for an event in a calendar it does not list, and has a job
    # look for one that is not there. The host may be asked to look as well, but
    # the booking is not cancelled.
    for job <- all_enqueued(worker: CheckGoogleBookingWorker),
        do: assert(:ok = perform_job(CheckGoogleBookingWorker, job.args))

    assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
  end

  defp booked(integration, user) do
    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: "primary"
      })

    assert :ok =
             perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "create"})

    meeting = Repo.reload!(meeting)
    assert meeting.seen_calendar_event_id == meeting.provider_event_id
    meeting
  end

  defp reconnect(integration, account_id) do
    assert {:ok, %{provider_account_id: ^account_id}} = sign_in(integration, account_id)
  end

  defp sign_in(integration, account_id) do
    CallbackPersistence.upsert("google", integration.user_id, integration.id, %{
      access_token: "new-access",
      refresh_token: "new-refresh",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
      scope: integration.oauth_scope,
      provider_account_id: account_id,
      provider_account_email: account_id && "#{account_id}@example.com"
    })
  end

  # Reads the booking calendar in full, as a sync the host asks for does.
  defp sync(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    SyncCycle.run(loaded, list_booking_calendar: true)
  end
end
