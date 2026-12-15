defmodule Tymeslot.CalendarGrid.EventVideoTeamsTest do
  @moduledoc """
  Microsoft Teams on a dashboard calendar grid event in an Outlook calendar.

  A Teams meeting is an Outlook event with an online meeting switched on.
  When the Teams integration and the Outlook calendar belong to the same
  Microsoft account, the meeting is attached to the grid event itself rather
  than written as a second event beside it, both when the event is created
  with Teams and when Teams is chosen for an existing event. On another
  account the meeting still needs an event of its own.

  The Outlook calendar is stubbed at `Tymeslot.CalendarMock`; the Teams
  provider runs for real, with Microsoft Graph stubbed at
  `Tymeslot.HTTPClientMock`, so every Graph request the provider makes is
  reported to the test in the order it was made.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.Test.CalendarGridHelpers

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventCreation
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.VideoSyncWorker

  setup :verify_on_exit!

  @account "entra-oid-organiser"
  @graph "https://graph.microsoft.com/v1.0"
  @grid_event_id "AAMk-grid-event"
  @own_event_id "AAMk-own-event"
  @zoom_url "https://zoom.us/j/86360699337"

  setup do
    user = insert(:user)

    calendar =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_id: @account,
        default_booking_calendar_id: "outlook-calendar-1"
      )

    stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      send(test_pid, {:graph, method, url, body})
      event_id = graph_event_id(method, url)

      {:ok,
       %Req.Response{
         status: if(method == :post, do: 201, else: 200),
         body:
           Jason.encode!(%{
             "id" => event_id,
             "onlineMeeting" => %{"joinUrl" => join_url(event_id)}
           })
       }}
    end)

    %{user: user, calendar: calendar, teams: insert_teams(user, @account)}
  end

  @planning %{
    uid: "040000008200E00074C5B7101A82E008-existing",
    provider: "outlook",
    provider_event_id: @grid_event_id,
    provider_calendar_id: "outlook-calendar-1",
    summary: "Planning",
    description: "Agenda",
    start_at: ~U[2030-06-01 09:00:00.000000Z],
    end_at: ~U[2030-06-01 10:00:00.000000Z]
  }

  describe "creating an Outlook event with Teams from the calendar's own account" do
    test "writes one event and attaches the meeting to it", ctx do
      expect_create()

      assert {:ok, result} = EventCreation.run_create_event(create_payload(ctx, ctx.teams))

      assert_received {:create, event_data}
      refute Map.has_key?(event_data, :conference_data)
      assert event_data.description == "Agenda"

      # Only the online meeting, on the event Outlook just named: a POST to
      # /me/events would be the second event this avoids.
      assert [{:patch, url, body}] = graph_requests()
      assert url == "#{@graph}/me/events/#{@grid_event_id}"
      assert Jason.decode!(body)["isOnlineMeeting"] == true

      assert result.meeting_url == join_url(@grid_event_id)
    end

    test "caches the Teams link on the grid event", ctx do
      expect_create()

      assert {:ok, %{event: event}} =
               Changes.create_event(ctx.user.id, create_payload(ctx, ctx.teams))

      {:ok, cached} = ProviderCalendarEventQueries.get_by_uid(ctx.calendar.id, event.uid)

      assert {cached.video_link, cached.video_integration_id} ==
               {join_url(@grid_event_id), ctx.teams.id}
    end

    test "writes no second event when Outlook does not name the event it created", ctx do
      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _context ->
        {:ok, %CreatedEvent{ical_uid: "040000008200E00074C5B7101A82E008-grid"}}
      end)

      assert {:ok, result} = EventCreation.run_create_event(create_payload(ctx, ctx.teams))

      # Nothing to attach the meeting to, and an event of its own now could
      # not reach the description already written: Graph is left alone.
      assert graph_requests() == []
      assert result.meeting_url == nil
    end
  end

  describe "creating an Outlook event with Teams from another account" do
    test "still gives the meeting an event of its own, linked from the description", ctx do
      other = insert_teams(ctx.user, "entra-oid-other")
      expect_create()

      assert {:ok, result} = EventCreation.run_create_event(create_payload(ctx, other))

      # The meeting's own event exists first, so its link can go into the
      # description the calendar is given.
      assert [{:graph, :post, url, _body}, {:create, event_data}] = mailbox()
      assert url == "#{@graph}/me/events"
      assert event_data.description == "Agenda\n\nJoin video call: #{join_url(@own_event_id)}"
      assert result.meeting_url == join_url(@own_event_id)
    end
  end

  describe "choosing Teams from the calendar's own account for an existing Outlook event" do
    test "attaches the meeting to the event and caches its link", ctx do
      event = insert_event(ctx.calendar, @planning)
      expect(Tymeslot.CalendarMock, :update_event, 0, fn _uid, _payload, _context -> :ok end)

      assert {:ok, url} = Changes.change_event_video(ctx.user.id, event, ctx.teams.id)
      assert url == join_url(@grid_event_id)

      assert [{:patch, patched, _body}] = graph_requests()
      assert patched == "#{@graph}/me/events/#{@grid_event_id}"

      row = reload(event)
      assert {row.video_link, row.video_integration_id} == {url, ctx.teams.id}
    end

    test "takes the previous room's line out first, and writes none for the meeting", ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")

      event =
        insert_event(ctx.calendar, @planning, %{
          description: "Agenda\n\nJoin video call: #{@zoom_url}",
          video_link: @zoom_url,
          video_integration_id: zoom.id
        })

      expect_update()

      assert {:ok, url} = Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      # The description write comes before the attach, so it cannot overwrite
      # the join details Outlook adds to the event with the meeting.
      assert [{:update, payload}, {:graph, :patch, _url, _body}] = mailbox()
      assert payload.description == "Agenda"
      refute Map.has_key?(payload, :conference_data)

      assert Changes.changed_event(ctx.user.id, event, ctx.teams.id, url).description ==
               "Agenda"

      assert_enqueued(worker: VideoSyncWorker, args: %{"room_id" => "86360699337"})
    end

    test "keeps the previous link and room when the meeting could not be attached", ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      event = insert_event(ctx.calendar, @planning, zoom_video(zoom))
      expect_update(2)
      stub_attach_answer(403, %{"error" => %{"code" => "ErrorAccessDenied", "message" => "No"}})

      assert {:error, {:http_error, 403, _message}} =
               Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert_previous_video_kept(event)
    end

    # Graph may apply the PATCH and the answer still not arrive, and Outlook
    # then has the meeting's join details in the event's body.
    test "takes the meeting the event was given when Graph's answer timed out", ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      event = insert_event(ctx.calendar, @planning, zoom_video(zoom))
      expect_update()
      stub_graph(patch: {:error, %Req.TransportError{reason: :timeout}}, get: meeting_on_event())

      assert {:ok, url} = Changes.change_event_video(ctx.user.id, event, ctx.teams.id)
      assert url == join_url(@grid_event_id)

      assert [{:update, stripped}, {:graph, :patch, _patch, _body}, {:graph, :get, read, _none}] =
               mailbox()

      assert stripped.description == "Agenda"
      assert read == "#{@graph}/me/events/#{@grid_event_id}"

      row = reload(event)
      assert {row.video_link, row.video_integration_id} == {url, ctx.teams.id}
      assert_enqueued(worker: VideoSyncWorker, args: %{"room_id" => "86360699337"})
    end

    test "puts the previous link back when a server error left the event without a meeting",
         ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      event = insert_event(ctx.calendar, @planning, zoom_video(zoom))
      expect_update(2)
      stub_graph(patch: {:ok, %Req.Response{status: 503, body: ""}}, get: no_meeting_on_event())

      assert {:error, {:http_error, 503, _message}} =
               Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert [
               {:update, _stripped},
               {:graph, :patch, _patch, _body},
               {:graph, :get, _read, _none},
               {:update, restored}
             ] = mailbox()

      assert restored.description == "Agenda\n\nJoin video call: #{@zoom_url}"
      row = reload(event)
      assert {row.video_link, row.video_integration_id} == {@zoom_url, zoom.id}
      refute_enqueued(worker: VideoSyncWorker)
    end

    test "puts neither link on an event it cannot read after Graph's answer timed out", ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      event = insert_event(ctx.calendar, @planning, zoom_video(zoom))
      expect_update()
      timeout = {:error, %Req.TransportError{reason: :timeout}}
      stub_graph(patch: timeout, get: timeout)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert [{:update, stripped}, {:graph, :patch, _patch, _body}, {:graph, :get, _read, _none}] =
               mailbox()

      assert stripped.description == "Agenda"
      assert reload(event).video_link == @zoom_url
      refute_enqueued(worker: VideoSyncWorker)
    end

    test "gives the meeting its own event while the Outlook event's id is unknown", ctx do
      event = insert_event(ctx.calendar, @planning, %{provider_event_id: nil})
      expect_update()

      assert {:ok, url} = Changes.change_event_video(ctx.user.id, event, ctx.teams.id)
      assert url == join_url(@own_event_id)

      assert [{:graph, :post, "#{@graph}/me/events", _body}, {:update, payload}] = mailbox()
      assert payload.description == "Agenda\n\nJoin video call: #{url}"
    end
  end

  describe "Teams from the calendar's own account for an event in a calendar shared with it" do
    setup ctx do
      calendar =
        ctx.calendar
        |> Changeset.change(
          calendar_list: [
            %{"id" => "outlook-calendar-1", "primary" => true, "selected" => true},
            %{
              "id" => "pat-cal",
              "selected" => true,
              "owner_name" => "Pat Principal",
              "owner_address" => "pat@example.com"
            }
          ]
        )
        |> Repo.update!()

      %{calendar: calendar}
    end

    test "switches the meeting on through that calendar when chosen for an existing event", ctx do
      event = insert_event(ctx.calendar, %{@planning | provider_calendar_id: "pat-cal"})

      assert {:ok, _url} = Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert [{:patch, patched, _body}] = graph_requests()
      assert patched == "#{@graph}/me/calendars/pat-cal/events/#{@grid_event_id}"
    end

    test "keeps the previous link and room, and says why, when Graph refuses the meeting",
         ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      shared = %{@planning | provider_calendar_id: "pat-cal"}
      event = insert_event(ctx.calendar, shared, zoom_video(zoom))
      expect_update(2)
      stub_attach_answer(403, %{"error" => %{"code" => "ErrorAccessDenied", "message" => "No"}})

      assert {:error, :teams_not_available_in_shared_calendar} =
               Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert_previous_video_kept(event)
    end

    test "keeps the previous link and room, and says why, when Graph returns no join link",
         ctx do
      zoom = insert(:video_integration, user: ctx.user, provider: "zoom")
      shared = %{@planning | provider_calendar_id: "pat-cal"}
      event = insert_event(ctx.calendar, shared, zoom_video(zoom))
      expect_update(2)
      stub_attach_answer(200, %{"id" => @grid_event_id, "isOnlineMeeting" => true})

      assert {:error, :teams_not_available_in_shared_calendar} =
               Changes.change_event_video(ctx.user.id, event, ctx.teams.id)

      assert_previous_video_kept(event)
    end

    test "switches the meeting on through that calendar when the event is created with it", ctx do
      expect_create()
      payload = put_in(create_payload(ctx, ctx.teams), [:creating, :calendar_id], "pat-cal")

      assert {:ok, _result} = EventCreation.run_create_event(payload)

      assert [{:patch, patched, _body}] = graph_requests()
      assert patched == "#{@graph}/me/calendars/pat-cal/events/#{@grid_event_id}"
    end
  end

  describe "choosing Teams from another account for an existing Outlook event" do
    test "gives the meeting an event of its own, linked from the description", ctx do
      other = insert_teams(ctx.user, "entra-oid-other")
      event = insert_event(ctx.calendar, @planning)
      expect_update()

      assert {:ok, url} = Changes.change_event_video(ctx.user.id, event, other.id)

      assert [{:graph, :post, "#{@graph}/me/events", _body}, {:update, payload}] = mailbox()
      assert payload.description == "Agenda\n\nJoin video call: #{url}"
    end
  end

  # The attached meeting's room id is the grid event's own Outlook id, so
  # deleting it as a room would delete the event.
  describe "an Outlook event whose Teams meeting is attached to it" do
    setup ctx do
      event =
        insert_event(ctx.calendar, @planning, %{
          video_link: join_url(@grid_event_id),
          video_integration_id: ctx.teams.id
        })

      %{event: event}
    end

    test "moving it to None deletes nothing on Graph and queues no room delete", ctx do
      assert {:ok, nil} = Changes.change_event_video(ctx.user.id, ctx.event, nil)

      assert graph_requests() == []
      refute_enqueued(worker: VideoSyncWorker)

      row = reload(ctx.event)
      assert {row.video_link, row.video_integration_id} == {nil, nil}
    end

    test "moving it to another room keeps the event and writes the new link", ctx do
      mirotalk = insert(:video_integration, user: ctx.user, provider: "mirotalk")
      new_url = "https://video.example.com/join/room-123"
      body = Jason.encode!(%{"room_id" => "room-123", "meeting_url" => new_url})

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: body}}
      end)

      expect_update()

      assert {:ok, ^new_url} =
               Changes.change_event_video(ctx.user.id, ctx.event, mirotalk.id)

      assert [{:update, payload}] = mailbox()
      assert payload.description == "Agenda\n\nJoin video call: #{new_url}"
      refute_enqueued(worker: VideoSyncWorker)
    end

    test "deleting it deletes the event once, through the calendar only", ctx do
      test_pid = self()

      expect(Tymeslot.CalendarMock, :delete_event, fn uid, _context, _opts ->
        send(test_pid, {:deleted, uid})
        :ok
      end)

      assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.event)

      assert_received {:deleted, _uid}
      assert graph_requests() == []
      refute_enqueued(worker: VideoSyncWorker)
    end
  end

  defp insert_teams(user, account_id) do
    insert(:video_integration,
      user: user,
      name: "Teams",
      provider: "teams",
      base_url: nil,
      api_key_encrypted: nil,
      access_token_encrypted: Encryption.encrypt("graph-access-token"),
      refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
      provider_account_id: account_id
    )
  end

  defp create_payload(ctx, video) do
    %{
      creating: %{
        title: "Planning",
        description: "Agenda",
        integration_id: ctx.calendar.id,
        calendar_id: "outlook-calendar-1",
        attendees: [],
        video_integration_id: video.id
      },
      user_id: ctx.user.id,
      start_at: ~U[2030-06-01 09:00:00Z],
      end_at: ~U[2030-06-01 10:00:00Z]
    }
  end

  # Outlook answers a create with the event it made: its Graph id, and the
  # iCalendar UID its sync keys the event by.
  defp expect_create do
    test_pid = self()

    expect(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
      send(test_pid, {:create, event_data})

      {:ok,
       CreatedEvent.from_provider_event(%{
         uid: @grid_event_id,
         ical_uid: "040000008200E00074C5B7101A82E008-grid",
         summary: event_data.summary
       })}
    end)
  end

  defp expect_update(times \\ 1) do
    test_pid = self()

    expect(Tymeslot.CalendarMock, :update_event, times, fn _uid, payload, _context ->
      send(test_pid, {:update, payload})
      :ok
    end)
  end

  # A grid event's video fields as a Zoom room left them: its link in the
  # description and on the cached row.
  defp zoom_video(zoom) do
    %{
      description: "Agenda\n\nJoin video call: #{@zoom_url}",
      video_link: @zoom_url,
      video_integration_id: zoom.id
    }
  end

  # Graph's answer to the PATCH that switches the meeting on.
  defp stub_attach_answer(status, body) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn :patch, url, _body, _headers, _opts ->
      send(test_pid, {:graph, :patch, url, nil})
      {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
    end)
  end

  # Graph's answers to the PATCH that switches the meeting on and to a GET of
  # the event, by method.
  defp stub_graph(answers) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      send(test_pid, {:graph, method, url, nil})
      Keyword.fetch!(answers, method)
    end)
  end

  defp meeting_on_event do
    body = %{"id" => @grid_event_id, "onlineMeeting" => %{"joinUrl" => join_url(@grid_event_id)}}
    {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
  end

  defp no_meeting_on_event,
    do: {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => @grid_event_id})}}

  # The description lost the Zoom line before the attach and was given it
  # back after the attach failed; the cached link and the Zoom room stay.
  defp assert_previous_video_kept(event) do
    assert [{:update, stripped}, {:graph, :patch, _url, _body}, {:update, restored}] =
             mailbox()

    assert stripped.description == "Agenda"
    assert restored.description == "Agenda\n\nJoin video call: #{@zoom_url}"

    row = reload(event)
    assert {row.video_link, row.video_integration_id} == {@zoom_url, event.video_integration_id}
    assert row.description == restored.description
    refute_enqueued(worker: VideoSyncWorker)
  end

  defp reload(event) do
    {:ok, row} = ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
    row
  end

  # A new event is created as the room's own; any other request addresses an
  # existing event by the id at the end of its path.
  defp graph_event_id(:post, _url), do: @own_event_id
  defp graph_event_id(_method, url), do: url |> String.split("/") |> List.last() |> URI.decode()

  defp join_url(event_id), do: "https://teams.microsoft.com/l/meetup-join/#{event_id}"

  defp graph_requests do
    for {:graph, method, url, body} <- mailbox(), do: {method, url, body}
  end

  # Every message the test has received so far, in the order it arrived.
  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end
end
