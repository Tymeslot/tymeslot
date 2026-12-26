defmodule Tymeslot.CalendarGrid.ImportedGoogleEventTest do
  @moduledoc """
  Changing an event Google holds under an id Tymeslot would not have chosen. The
  id of an event imported into Google begins with an underscore, which Google
  does not take in an id it is given, and an occurrence's adds its date. Google
  finds the event by exactly the id it gave, so every change has to send that
  one.

  The changes run down to the HTTP client, behind which Google holds the event
  under its id and answers 404 for any other.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.CalendarGridHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.ColourWriteBackWorker
  alias Tymeslot.Workers.EmailWorker

  @imported "_84sk6d1n64p46b9h7513ib9k8p2kab9p6gs4aba26kok4cq36kojch218c"
  @occurrence @imported <> "_20260602T090000Z"
  @calendar "team@example.com"

  @event %{
    uid: "0E3F@client.example.com",
    summary: "Standup",
    provider_calendar_id: @calendar,
    start_at: ~U[2026-06-02 09:00:00.000000Z],
    end_at: ~U[2026-06-02 09:30:00.000000Z]
  }

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      google_calendar_api_module: CalendarAPI
    )

    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        refresh_token_encrypted: Encryption.encrypt("refresh_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
        oauth_scope: "https://www.googleapis.com/auth/calendar"
      )

    %{user: user, integration: integration}
  end

  for {kind, id, series} <- [
        {"a single event", @imported, nil},
        {"an occurrence", @occurrence, @imported}
      ] do
    describe "#{kind}" do
      setup %{integration: integration} do
        id = unquote(id)
        hold(id)

        attrs = [provider_event_id: id, recurring_event_id: unquote(series)]
        %{id: id, event: insert_event(integration, @event, attrs)}
      end

      test "is deleted from Google", ctx do
        assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.event, :occurrence)

        assert_received {:done, :delete, @calendar, id}
        assert id == ctx.id
        refute cached?(ctx.event)
      end

      test "is edited", ctx do
        assert {:ok, _updated} =
                 Changes.update_event(ctx.user.id, ctx.event, %{summary: "Renamed"})

        assert_received {:done, :put, @calendar, id}
        assert id == ctx.id
      end

      test "takes a colour", ctx do
        {:ok, _override} =
          ColourOverrideQueries.set_external(
            ctx.user.id,
            ctx.integration.id,
            ctx.event.uid,
            "grape"
          )

        assert :ok =
                 perform_job(ColourWriteBackWorker, %{
                   user_id: ctx.user.id,
                   integration_id: ctx.integration.id,
                   uid: ctx.event.uid
                 })

        assert_received {:done, :patch, @calendar, id}
        assert id == ctx.id
      end

      test "is found when asked for", ctx do
        ref = %{uid: ctx.event.uid, provider_event_id: ctx.id, calendar_id: @calendar}

        assert {:ok, [found]} = Events.fetch_event(ref, {ctx.integration.id, ctx.user.id})
        assert found.provider_event_id == ctx.id
      end
    end
  end

  test "a series is moved to another calendar", ctx do
    hold(@imported)
    attrs = [provider_event_id: @occurrence, recurring_event_id: @imported]
    event = insert_event(ctx.integration, @event, attrs)
    destination = %{integration: ctx.integration, calendar_id: "projects@example.com"}

    assert {:ok, _moved} = Changes.move_event(ctx.user.id, event, destination)
    assert_received {:done, :post, @calendar, @imported}
  end

  # The id made from the UID is of no event at all, so that Google does not know
  # it says nothing of this one.
  test "a delete without the event's id does not take a 404 for done", ctx do
    hold(@imported)
    event = insert_event(ctx.integration, @event, provider_event_id: nil)

    meeting =
      insert(:meeting,
        organizer_user_id: ctx.user.id,
        calendar_integration_id: ctx.integration.id,
        calendar_uid: event.uid,
        status: :confirmed
      )

    assert {:error, %{reason: :unconfirmed}} = Changes.delete_event(ctx.user.id, event)

    refute_received {:done, :delete, _calendar, _id}
    assert cached?(event)
    assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
    refute_enqueued(worker: EmailWorker)
  end

  # Google, holding the event `id` alone.
  defp hold(id) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      "/calendar/v3/" <> path = URI.parse(url).path

      case path |> String.split("/") |> Enum.map(&URI.decode/1) do
        ["calendars", @calendar, "events", ^id | _action] ->
          send(test_pid, {:done, method, @calendar, id})
          answer(method, id)

        ["users", "me", "calendarList"] ->
          json(200, %{"items" => [%{"id" => @calendar, "accessRole" => "owner"}]})

        _no_such_event ->
          json(404, %{"error" => %{"message" => "Not Found"}})
      end
    end)
  end

  defp answer(:delete, _id), do: {:ok, %Req.Response{status: 204, body: ""}}

  defp answer(_method, id) do
    json(200, %{
      "id" => id,
      "iCalUID" => @event.uid,
      "status" => "confirmed",
      "start" => %{"dateTime" => "2026-06-02T09:00:00Z"},
      "end" => %{"dateTime" => "2026-06-02T09:30:00Z"}
    })
  end

  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}

  defp cached?(event),
    do:
      match?(
        {:ok, _row},
        ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
      )
end
