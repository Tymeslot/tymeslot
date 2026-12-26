defmodule Tymeslot.Workers.SyncGoogleCalendarWorkerRefusedCalendarTest do
  @moduledoc """
  A calendar shared with a Google account that Google no longer lets it read.
  The sync completes without it, but the booking page lists every blocking
  calendar live and offers no times, so the host is emailed and every page of
  the dashboard says so, until the calendar can be listed again.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Test.UnreadableCalendarEmails

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  @refused {:error, :unauthorized, "Forbidden"}
  @failing {:error, :server_error, "Backend Error"}

  setup do
    host = insert(:user)

    # Read in this order (`Google.CalendarCopies`).
    integration =
      insert(:calendar_integration,
        user: host,
        provider: "google",
        google_sync_token: "token",
        default_booking_calendar_id: "own@example.com",
        calendar_list: [
          %{"id" => "own@example.com", "name" => "Own", "primary" => true, "selected" => true},
          %{"id" => "team", "name" => "Team", "selected" => true, "owner_name" => "Pat"},
          %{"id" => "club", "name" => "Club", "selected" => true, "owner_name" => "Pat"}
        ]
      )

    stub(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, %{events: [], next_sync_token: "token"}}
    end)

    %{host: host, integration: integration}
  end

  test "closes the page, is emailed about once and ends once it is shared again", %{
    host: host,
    integration: integration
  } do
    google_answers(%{"team" => @refused})
    for _cycle <- 1..2, do: assert(:ok = sync(integration))

    assert [%{args: %{"calendar_id" => "team"}} = email] = unreadable_emails(integration)
    assert Calendar.booking_page_health(host.id) == {:calendars_refused, ["Team (Pat)"]}

    assert :ok = deliver(email)
    assert_received {:unreadable_calendar, %{name: "Team (Pat)", takes_bookings?: false}}

    a_day_passes(email)
    for _cycle <- 1..2, do: assert(:ok = sync(integration))
    assert length(unreadable_emails(integration)) == 1

    google_answers(%{})
    assert :ok = sync(integration)

    assert Repo.reload!(integration).reads_refused_calendar_id == nil
    assert Calendar.booking_page_health(host.id) == :taking_bookings
  end

  test "is told of when Google's refusal does not say that access is missing", %{
    integration: integration
  } do
    google_answers(%{
      "team" => {:error, :refused, "You need to have reader access to this calendar."}
    })

    assert :ok = sync(integration)

    assert [%{args: %{"calendar_id" => "team"}}] = unreadable_emails(integration)
    assert_received {:listed, "club"}
  end

  test "is told of beside a calendar whose read fails the sync", %{integration: integration} do
    google_answers(%{"team" => @refused, "club" => @failing})

    assert {:error, _reason} = sync(integration)

    assert [%{args: %{"calendar_id" => "team"}}] = unreadable_emails(integration)
  end

  test "stays recorded over syncs that end before it is asked for", %{integration: integration} do
    google_answers(%{"club" => @refused})
    assert :ok = sync(integration)
    assert Repo.reload!(integration).reads_refused_calendar_id == "club"

    # Its turn comes after Team's.
    google_answers(%{"team" => @failing})
    assert {:error, _reason} = sync(integration)
    assert Repo.reload!(integration).reads_refused_calendar_id == "club"

    # The booking calendar's delta comes before both.
    stub(GoogleCalendarAPIMock, :list_events_incremental, fn _integration -> @failing end)
    assert {:error, _reason} = sync(integration)
    assert Repo.reload!(integration).reads_refused_calendar_id == "club"
  end

  test "ends when the calendar is gone from Google", %{host: host, integration: integration} do
    google_answers(%{"team" => @refused})
    assert :ok = sync(integration)

    google_answers(%{"team" => {:error, :not_found, "Not Found"}})
    assert :ok = sync(integration)

    assert Repo.reload!(integration).reads_refused_calendar_id == nil
    assert Calendar.booking_page_health(host.id) == :taking_bookings
  end

  test "opens the page once its host sets it to show only, with no email", %{
    host: host,
    integration: integration
  } do
    google_answers(%{"team" => @refused})
    assert :ok = sync(integration)
    [email] = unreadable_emails(integration)

    {:ok, _shown} = Calendar.set_calendar_state(host.id, integration.id, "team", :show)
    assert Calendar.booking_page_health(host.id) == :taking_bookings
    assert {:discard, _reason} = deliver(email)

    assert :ok = sync(integration)
    assert Repo.reload!(integration).reads_refused_calendar_id == nil
  end

  # A booking calendar always blocks, so its host has to move the bookings
  # before they can stop it closing the page.
  test "is told of when only a meeting type books into it, until bookings go elsewhere", %{
    host: host,
    integration: integration
  } do
    meeting_type =
      insert(:meeting_type,
        user: host,
        calendar_integration: integration,
        target_calendar_id: "team"
      )

    google_answers(%{"team" => @refused})
    for _cycle <- 1..2, do: assert(:ok = sync(integration))

    assert [%{args: %{"calendar_id" => "team"}} = email] = unreadable_emails(integration)
    assert Calendar.booking_page_health(host.id) == {:calendars_refused, ["Team (Pat)"]}
    refute Repo.reload!(integration).needs_reauth

    assert :ok = deliver(email)
    assert_received {:unreadable_calendar, %{name: "Team (Pat)", takes_bookings?: true}}

    assert {:error, :booking_calendar} =
             Calendar.set_calendar_state(host.id, integration.id, "team", :show)

    meeting_type |> Changeset.change(target_calendar_id: "own@example.com") |> Repo.update!()
    {:ok, _shown} = Calendar.set_calendar_state(host.id, integration.id, "team", :show)
    assert Calendar.booking_page_health(host.id) == :taking_bookings
  end

  # A calendar `answers` does not name is read, and empty.
  defp google_answers(answers) do
    stub(GoogleCalendarAPIMock, :list_events, fn _integration, id, _from, _to ->
      send(self(), {:listed, id})
      Map.get(answers, id, {:ok, []})
    end)
  end

  defp sync(integration) do
    perform_job(SyncGoogleCalendarWorker, %{"calendar_integration_id" => integration.id})
  end
end
