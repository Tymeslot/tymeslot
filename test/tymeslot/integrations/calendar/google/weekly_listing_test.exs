defmodule Tymeslot.Integrations.Calendar.Google.WeeklyListingTest do
  @moduledoc """
  The booking calendar of a Google integration is listed in full once a week,
  so that the occurrences of a series nobody edits are cached as they come
  within the sync window, though no delta names them.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.FullListing
  alias Tymeslot.Integrations.Calendar.OwnerActions
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  setup :verify_on_exit!

  setup do
    stub(GoogleCalendarAPIMock, :get_series_master, fn _integration, _calendar, _master ->
      {:error, :not_found, "Not found"}
    end)

    start = DateTime.utc_now() |> DateTime.add(360, :day) |> DateTime.truncate(:second)
    %{occurrence: occurrence("standup", start), start: start}
  end

  test "an unedited series' later occurrences are cached as they come into the window", ctx do
    integration = google(last_full_sync_at: days_ago(8))
    expect_delta([])
    expect_listing({:ok, [ctx.occurrence]})

    assert :ok = sync(integration)

    assert [%{recurring_event_id: "standup", start_at: at}] = cached(integration)
    assert DateTime.compare(at, ctx.start) == :eq
    assert_listed_now(integration)
  end

  test "the listing removes what the calendar lost, as a requested one does", ctx do
    integration = google(last_full_sync_at: days_ago(8))

    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider_event_id: "gone",
      uid: "gone",
      start_at: days_ago(-3),
      end_at: DateTime.add(days_ago(-3), 1, :hour),
      updated_at: DateTime.add(DateTime.utc_now(:microsecond), -1, :day)
    )

    expect_delta([])
    expect_listing({:ok, [ctx.occurrence]})

    assert :ok = sync(integration)
    assert [%{recurring_event_id: "standup"}] = cached(integration)
  end

  test "one listed within the week reads the delta alone" do
    listed_at = days_ago(6)
    integration = google(last_full_sync_at: listed_at)
    expect_delta([])

    assert :ok = sync(integration)
    assert Repo.reload!(integration).last_full_sync_at == listed_at
  end

  test "a requested listing and a bootstrap both count as the week's", ctx do
    requested = google(last_full_sync_at: days_ago(3))
    expect_delta([])
    expect_listing({:ok, [ctx.occurrence]})
    assert {:ok, %{args: args}} = SyncGoogleCalendarWorker.enqueue(requested.id)
    assert :ok = perform_job(SyncGoogleCalendarWorker, args)
    assert_listed_now(requested)

    connected = google(last_full_sync_at: nil, google_sync_token: nil)

    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:error, :no_sync_token}
    end)

    expect(GoogleCalendarAPIMock, :bootstrap_sync, fn _integration ->
      {:ok, %{events: [ctx.occurrence], next_sync_token: "first"}}
    end)

    assert :ok = sync(connected)
    assert_listed_now(connected)
  end

  test "one with no recorded listing is listed by the first sync once switched on again", ctx do
    integration = google(last_full_sync_at: nil, is_active: false)

    assert {:ok, %{is_active: true}} =
             OwnerActions.toggle_integration(integration.user_id, integration.id)

    # Whichever day of the week that is.
    switched_on = Repo.reload!(integration)
    now = DateTime.utc_now()
    assert Enum.all?(0..6, &FullListing.due?(switched_on, DateTime.add(now, &1, :day)))

    expect_delta([])
    expect_listing({:ok, [ctx.occurrence]})
    assert :ok = sync(integration)
    assert [%{recurring_event_id: "standup"}] = cached(integration)
    assert_listed_now(integration)
  end

  for {name, answer} <- [
        refused: {:error, :unauthorized, "401"},
        failed: {:error, :network_error, "HTTP 500"},
        too_long: {:error, :too_many_pages, "Too many pages"}
      ] do
    @answer answer

    test "a listing that is #{name} is not recorded, and the delta still does its work", ctx do
      listed_at = days_ago(8)
      integration = google(last_full_sync_at: listed_at)
      expect_delta([ctx.occurrence])
      expect_listing(@answer)

      expect(GoogleCalendarAPIMock, :list_instances, fn _integration,
                                                        "primary",
                                                        "standup",
                                                        _from,
                                                        _to ->
        {:ok, [ctx.occurrence, occurrence("standup", DateTime.add(ctx.start, 1, :day))]}
      end)

      assert :ok = sync(integration)
      assert length(cached(integration)) == 2

      assert %{last_full_sync_at: ^listed_at, google_sync_token: "next"} =
               Repo.reload!(integration)
    end
  end

  test "calendars with no recorded listing are spread over the days of a week" do
    now = DateTime.utc_now()
    ids = Enum.to_list(1..14)

    due_by_day =
      for day <- 0..6 do
        at = DateTime.add(now, day, :day)

        Enum.filter(ids, fn id ->
          FullListing.due?(%CalendarIntegrationSchema{id: id, last_full_sync_at: nil}, at)
        end)
      end

    assert Enum.map(due_by_day, &length/1) == List.duplicate(2, 7)
    assert due_by_day |> List.flatten() |> Enum.sort() == ids
  end

  defp google(attrs) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          provider: "google",
          google_sync_token: "token",
          default_booking_calendar_id: "primary",
          calendar_list: [%{"id" => "primary", "selected" => true, "name" => "Primary"}]
        ],
        attrs
      )
    )
  end

  defp sync(%{id: id}),
    do: perform_job(SyncGoogleCalendarWorker, %{"calendar_integration_id" => id})

  defp expect_delta(events) do
    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, %{events: events, next_sync_token: "next"}}
    end)
  end

  defp expect_listing(answer) do
    expect(GoogleCalendarAPIMock, :list_events, fn _integration, "primary", _from, _to ->
      answer
    end)
  end

  defp occurrence(master, start) do
    from = DateTime.to_iso8601(start)

    %{
      "id" => "#{master}_#{Calendar.strftime(start, "%Y%m%dT%H%M%SZ")}",
      "iCalUID" => "#{master}@google.com",
      "recurringEventId" => master,
      "originalStartTime" => %{"dateTime" => from},
      "status" => "confirmed",
      "summary" => "Standup",
      "start" => %{"dateTime" => from},
      "end" => %{"dateTime" => start |> DateTime.add(30, :minute) |> DateTime.to_iso8601()}
    }
  end

  defp cached(integration),
    do: Repo.all_by(ProviderCalendarEventSchema, calendar_integration_id: integration.id)

  defp assert_listed_now(integration) do
    listed_at = Repo.reload!(integration).last_full_sync_at
    assert DateTime.diff(DateTime.utc_now(), listed_at) in 0..60
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(:second), -days, :day)
end
