defmodule Tymeslot.Integrations.Calendar.Outlook.SharedCalendarEventsTest do
  @moduledoc """
  Reading single events of a Microsoft 365 account that lists calendars other
  people share with it, down to HTTP.

  A shared calendar refusing a read must not stop the account's own events
  from being found, and an event in another person's calendar is reached
  through that calendar: Graph does not resolve it by id from the account's
  own mailbox.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Test.CalendarGridHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.Provider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker

  @standup %{
    summary: "Standup",
    start_at: ~U[2026-06-02 09:00:00.000000Z],
    end_at: ~U[2026-06-02 09:30:00.000000Z]
  }

  @host %{"name" => "Host", "address" => "host@example.com"}
  @pat %{"name" => "Pat Principal", "address" => "pat@example.com"}

  # The account's mailbox: its default calendar and a second own calendar,
  # a calendar Pat delegates to it with edit rights, and one Jo shares read
  # only.
  @calendars [
    %{"id" => "own-default", "isDefaultCalendar" => true, "canEdit" => true, "owner" => @host},
    %{"id" => "own-projects", "isDefaultCalendar" => false, "canEdit" => true, "owner" => @host},
    %{"id" => "pat-cal", "isDefaultCalendar" => false, "canEdit" => true, "owner" => @pat},
    %{
      "id" => "jo-cal",
      "isDefaultCalendar" => false,
      "canEdit" => false,
      "owner" => %{"name" => "Jo", "address" => "jo@example.com"}
    }
  ]

  setup :verify_on_exit!

  setup do
    stub_with(Tymeslot.CalendarMock, Operations)
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    %{user: insert(:user)}
  end

  describe "deleting an own event that moved, while a shared calendar refuses" do
    test "finds the event in the account's own calendar and keeps the booking", %{user: user} do
      event = insert_event(outlook(user), @standup, outlook_row("old-id", uid: "ical-1"))
      meeting = booking(user, event)

      graph(%{
        {:events, "own-projects"} => ok([%{"id" => "new-id", "iCalUId" => "ical-1"}]),
        {:events, "pat-cal"} => forbidden(),
        {:event, "/me/events/new-id"} => ok_event("new-id", "ical-1")
      })

      assert Changes.delete_event(user.id, event) == refused(:not_found)
      assert_kept(event, meeting)
    end

    test "does not count it gone when no calendar holds it but a shared one refused", %{
      user: user
    } do
      event = insert_event(outlook(user), @standup, outlook_row("old-id", uid: "ical-1"))
      meeting = booking(user, event)

      graph(%{{:events, "pat-cal"} => forbidden()})

      assert Changes.delete_event(user.id, event) == unconfirmed(:unauthorized)
      assert_kept(event, meeting)
    end

    test "fails as before when one of the account's own calendars refuses", %{user: user} do
      event = insert_event(outlook(user), @standup, outlook_row("old-id", uid: "ical-1"))
      meeting = booking(user, event)

      graph(%{
        {:events, "own-projects"} => forbidden(),
        {:events, "pat-cal"} => ok([%{"id" => "new-id", "iCalUId" => "ical-1"}])
      })

      assert Changes.delete_event(user.id, event) == unconfirmed(:unauthorized)
      assert_kept(event, meeting)
    end
  end

  describe "fetching an event in another person's calendar" do
    test "reads it through that calendar", %{user: user} do
      integration = outlook(user, calendar_list: listed_calendars())

      graph(%{{:event, "/me/calendars/pat-cal/events/pat-evt"} => ok_event("pat-evt", "ical-p")})

      assert {:ok, [fetched]} =
               Provider.fetch_event(integration, %{
                 provider_event_id: "pat-evt",
                 ical_uid: "ical-p",
                 calendar_id: "pat-cal"
               })

      assert fetched.provider_event_id == "pat-evt"
    end

    test "reads one found moved into it by its UID through that calendar", %{user: user} do
      integration = outlook(user, calendar_list: listed_calendars())

      graph(%{
        {:events, "pat-cal"} => ok([%{"id" => "moved-evt", "iCalUId" => "ical-m"}]),
        {:event, "/me/calendars/pat-cal/events/moved-evt"} => ok_event("moved-evt", "ical-m")
      })

      assert {:ok, [fetched]} =
               Provider.fetch_event(integration, %{
                 provider_event_id: "old-evt",
                 ical_uid: "ical-m",
                 calendar_id: "own-default"
               })

      assert fetched.provider_event_id == "moved-evt"
    end
  end

  # Graph as seen by this account: `answers` maps a calendar's event lookup
  # (`{:events, calendar_id}`) or a single event's path (`{:event, path}`) to
  # its response. Every other lookup finds nothing, every other event is 404,
  # as Graph answers `/me/events/{id}` for an event in another person's
  # mailbox, and Jo's read-only calendar is never to be asked.
  defp graph(answers) do
    stub(Tymeslot.HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      path = String.replace_prefix(URI.parse(url).path, "/v1.0", "")

      case {method, String.split(path, "/", trim: true)} do
        {:delete, _segments} ->
          not_found()

        {:get, ["me", "calendars"]} ->
          ok(@calendars)

        {:get, ["me", "calendars", "jo-cal", "events"]} ->
          flunk("a read-only calendar was asked for a moved event")

        {:get, ["me", "calendars", calendar_id, "events"]} ->
          Map.get(answers, {:events, calendar_id}, ok([]))

        {:get, _event_path} ->
          Map.get(answers, {:event, path}, not_found())
      end
    end)
  end

  # `@calendars` as discovery stores them.
  defp listed_calendars do
    [
      %{"id" => "own-default", "name" => "Calendar", "primary" => true, "selected" => true},
      %{"id" => "own-projects", "name" => "Projects"},
      %{
        "id" => "pat-cal",
        "name" => "Calendar",
        "owner_name" => "Pat Principal",
        "owner_address" => "pat@example.com"
      },
      %{
        "id" => "jo-cal",
        "name" => "Calendar",
        "read_only" => true,
        "owner_name" => "Jo",
        "owner_address" => "jo@example.com"
      }
    ]
  end

  defp ok(values),
    do: {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"value" => values})}}

  defp ok_event(id, uid),
    do:
      {:ok,
       %Req.Response{
         status: 200,
         body:
           Jason.encode!(%{
             "id" => id,
             "iCalUId" => uid,
             "subject" => "Standup",
             "start" => %{"dateTime" => "2026-06-02T09:00:00", "timeZone" => "UTC"},
             "end" => %{"dateTime" => "2026-06-02T09:30:00", "timeZone" => "UTC"}
           })
       }}

  defp forbidden,
    do:
      {:ok,
       %Req.Response{
         status: 403,
         body: ~s({"error":{"code":"ErrorAccessDenied","message":"Access is denied."}})
       }}

  defp not_found,
    do: {:ok, %Req.Response{status: 404, body: ~s({"error":{"message":"Not Found"}})}}

  defp refused(reason), do: {:error, %{reason: reason, retry: :not_queued}}

  defp unconfirmed(cause),
    do: {:error, %{reason: :unconfirmed, cause: cause, retry: :not_queued}}

  defp assert_kept(event, meeting) do
    {:ok, kept} = MeetingQueries.get_meeting(meeting.id)
    assert {kept.status, kept.calendar_sync_status} == {meeting.status, nil}
    refute_enqueued(worker: EmailWorker)

    assert {:ok, %{sync_state: "synced"}} =
             ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
  end

  defp booking(user, event),
    do:
      insert(:meeting,
        organizer_user_id: user.id,
        calendar_integration_id: event.calendar_integration_id,
        provider_event_id: event.provider_event_id
      )

  defp outlook(user, attrs \\ []),
    do:
      insert(
        :calendar_integration,
        [
          user: user,
          provider: "outlook",
          oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared",
          provider_account_email: "host@example.com",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        ] ++ attrs
      )

  defp outlook_row(id, attrs),
    do: [provider_event_id: id, provider_calendar_id: "own-default"] ++ attrs
end
