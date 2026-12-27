defmodule Tymeslot.Bookings.OutlookReconnectedAccountTest do
  @moduledoc """
  An Outlook integration that never recorded which account it is connected to,
  reconnected. Nothing says whether that is still the same account, so what
  Graph goes on reporting of the old one, and the jobs queued for it, are not
  answered from the new one: a booking whose event the account now connected
  never held is not taken for one whose event was deleted.

  Graph is simulated over the HTTP client (`Tymeslot.Test.FakeOutlookGraph`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.GraphSubscription
  alias Tymeslot.Integrations.Calendar.Webhooks
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.FakeOutlookGraph
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.CheckOutlookBookingWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  @other_account "Integration connected to another account"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    with_scoped_config(:tymeslot, webhook_base_url: "https://app.example.com")
    graph = FakeOutlookGraph.start()
    {booking_calendar, _other_calendar} = FakeOutlookGraph.calendars()
    %{user: user} = create_always_bookable_profile()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_id: nil,
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: booking_calendar,
        calendar_list: [
          %{"id" => booking_calendar, "name" => "Calendar", "primary" => true, "selected" => true}
        ],
        graph_subscription_id: "old-subscription-#{System.unique_integer([:positive])}",
        graph_client_state: "old-client-state",
        graph_subscription_expires_at: DateTime.add(DateTime.utc_now(:second), 1, :day),
        graph_delta_link:
          "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old",
        graph_calendar_feeds: %{booking_calendar => %{"unswept_since" => nil}},
        last_full_sync_at: DateTime.utc_now(:second)
      )

    %{graph: graph, integration: integration, meeting: booked(integration, user)}
  end

  for path <- [:booking_calendar, nil] do
    test "a booking stands when the old account reports a change, booked into #{inspect(path)}",
         ctx do
      unless unquote(path),
        do: ctx.meeting |> Changeset.change(calendar_path: nil) |> Repo.update!()

      FakeOutlookGraph.switch_account(ctx.graph)
      reconnect(ctx.integration, "another-account")
      notify(ctx.integration, ctx.meeting)

      refute_enqueued(worker: SyncOutlookCalendarWorker)

      refresh(ctx.integration)
      refresh(ctx.integration)
      assert_stands(ctx.meeting)
    end
  end

  test "a notification queued before the reconnect is not answered from the new account", ctx do
    notify(ctx.integration, ctx.meeting)
    FakeOutlookGraph.switch_account(ctx.graph)
    reconnect(ctx.integration, "another-account")

    assert {:discard, @other_account} = run_queued(SyncOutlookCalendarWorker)
    assert_stands(ctx.meeting)
  end

  test "a check queued before the reconnect is not answered from the new account", ctx do
    FakeOutlookGraph.move(ctx.graph, ctx.meeting.provider_event_id)
    notify(ctx.integration, ctx.meeting)
    assert :ok = run_queued(SyncOutlookCalendarWorker)
    assert_enqueued(worker: CheckOutlookBookingWorker)

    FakeOutlookGraph.switch_account(ctx.graph)
    reconnect(ctx.integration, "another-account")

    assert {:discard, @other_account} = run_queued(CheckOutlookBookingWorker)
    assert_stands(ctx.meeting)
  end

  test "a read of the old account that ends after the reconnect changes nothing", ctx do
    {:ok, before} = CalendarIntegrationQueries.get(ctx.integration.id)
    reconnect(ctx.integration, "another-account")

    removal = %{provider_event_id: ctx.meeting.provider_event_id, uid: nil}
    assert {:error, :account_changed} = FeedHoldings.remove(before, :notification, [removal])

    assert {:error, %Changeset{}} =
             CalendarIntegrationWebhookQueries.update_graph_subscription(before, %{
               graph_subscription_id: "of-the-old-account"
             })

    assert {:error, %Changeset{}} =
             CalendarIntegrationWebhookQueries.update_delta_link(before, "of-the-old-account")

    assert_stands(ctx.meeting)

    assert %{
             graph_subscription_id: nil,
             graph_client_state: nil,
             graph_subscription_expires_at: nil,
             graph_delta_link: nil,
             graph_calendar_feeds: feeds
           } = Repo.reload!(ctx.integration)

    assert feeds == %{}
  end

  test "a booking stands when a first read of the old account ends after the reconnect", ctx do
    {:ok, before} = CalendarIntegrationQueries.get(ctx.integration.id)
    reconnect(ctx.integration, "another-account")
    assert {:error, _not_stored} = GraphSubscription.bootstrap_sync(before)
    assert Repo.reload!(ctx.meeting).seen_calendar_event_id == nil

    FakeOutlookGraph.switch_account(ctx.graph)
    refresh(ctx.integration)
    refresh(ctx.integration)
    assert_stands(ctx.meeting)
  end

  test "a booking is cancelled when its event is deleted after the same account is reconnected",
       ctx do
    # Left from before, it must not stand in for the check of the deletion.
    notify(ctx.integration, ctx.meeting)

    reconnect(ctx.integration, "same-account")
    refresh(ctx.integration)

    assert %{graph_subscription_id: "subscription-1"} = Repo.reload!(ctx.integration)

    FakeOutlookGraph.delete(ctx.graph, ctx.meeting.provider_event_id)
    notify(Repo.reload!(ctx.integration), ctx.meeting)

    results = for job <- all_enqueued(worker: SyncOutlookCalendarWorker), do: run(job)
    assert Enum.sort(results) == [:ok, {:discard, @other_account}]

    assert :ok = run_queued(CheckOutlookBookingWorker)
    assert Repo.reload!(ctx.meeting).status == :cancelled
  end

  test "a sign-in that names no account is refused and changes nothing", ctx do
    integration = Repo.reload!(ctx.integration)
    meeting = Repo.reload!(ctx.meeting)
    FakeOutlookGraph.switch_account(ctx.graph)

    assert {:error, "Could not verify your account identity." <> _rest} =
             sign_in(ctx.integration, nil)

    # The tokens and the sync position included.
    assert Repo.reload!(ctx.integration) == integration
    assert Repo.reload!(ctx.meeting) == meeting
  end

  test "a reconnect of an integration that has recorded its account forgets nothing", ctx do
    ctx.integration |> Changeset.change(provider_account_id: "same-account") |> Repo.update!()
    before = Repo.reload!(ctx.integration)
    reconnect(ctx.integration, "same-account")

    kept = [
      :graph_subscription_id,
      :graph_client_state,
      :graph_subscription_expires_at,
      :graph_delta_link,
      :graph_calendar_feeds
    ]

    assert Map.take(Repo.reload!(ctx.integration), kept) == Map.take(before, kept)
  end

  defp booked(integration, user) do
    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: integration.default_booking_calendar_id
      })

    assert :ok =
             perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "create"})

    Repo.reload!(meeting)
  end

  defp reconnect(integration, account_id) do
    assert {:ok, %{provider_account_id: ^account_id}} = sign_in(integration, account_id)
  end

  defp sign_in(integration, account_id) do
    CallbackPersistence.upsert("outlook", integration.user_id, integration.id, %{
      access_token: "new-access",
      refresh_token: "new-refresh",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
      scope: integration.oauth_scope,
      provider_account_id: account_id,
      provider_account_email: account_id && "#{account_id}@example.com"
    })
  end

  # Graph reports a change of the meeting's event through the subscription
  # `integration` was read with.
  defp notify(integration, meeting) do
    assert :ok =
             Webhooks.handle_outlook_notifications([
               %{
                 "subscriptionId" => integration.graph_subscription_id,
                 "clientState" => integration.graph_client_state,
                 "resourceData" => %{"id" => meeting.provider_event_id}
               }
             ])
  end

  defp refresh(integration) do
    assert :ok =
             perform_job(RefreshOutlookCalendarWorker, %{
               "calendar_integration_id" => integration.id
             })
  end

  defp run_queued(worker) do
    assert [job] = all_enqueued(worker: worker)
    run(job)
  end

  defp run(job) do
    result = perform_job(Module.safe_concat([job.worker]), job.args)
    Repo.delete!(job)
    result
  end

  defp assert_stands(meeting) do
    refute_enqueued(worker: CheckOutlookBookingWorker)
    refute_enqueued(worker: EmailWorker)
    assert Repo.reload!(meeting).status == meeting.status
  end
end
