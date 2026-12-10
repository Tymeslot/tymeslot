defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManagerMeetingCalendarTest do
  @moduledoc """
  A booking's reschedule and cancellation are written to the calendar the
  booking was made in, not to its integration's default booking calendar.

  A meeting type can book into any writable calendar of its integration, and
  the meeting records that calendar as `calendar_path`. These tests drive the
  update and delete of a meeting's event down to the HTTP client, so the
  request URL shows which calendar was addressed.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookAPI
  alias Tymeslot.Integrations.Calendar.Runtime.EventOperations
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  @event_data %{
    summary: "Rescheduled",
    start_time: ~U[2026-12-15 10:00:00Z],
    end_time: ~U[2026-12-15 11:00:00Z]
  }

  describe "an Outlook booking" do
    setup do
      with_scoped_config(:tymeslot, :outlook_calendar_api_module, OutlookAPI)

      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          default_booking_calendar_id: "default-cal",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      %{user: user, integration: integration}
    end

    test "a meeting's reschedule targets the calendar it was booked into", ctx do
      meeting = outlook_meeting(ctx, "other-cal")
      test_pid = self()

      expect(HTTPClientMock, :request, fn :patch, url, _body, _headers, _opts ->
        send(test_pid, {:patched, url})
        {:ok, %Req.Response{status: 200, body: Jason.encode!(graph_event("event-1"))}}
      end)

      assert :ok = EventOperations.update_event("event-1", @event_data, meeting)
      assert_received {:patched, url}
      assert url =~ "/me/calendars/other-cal/events/event-1"
    end

    test "a meeting's cancellation deletes from the calendar it was booked into", ctx do
      meeting = outlook_meeting(ctx, "other-cal")
      test_pid = self()

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        send(test_pid, {:deleted, url})
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = EventOperations.delete_event("event-1", meeting, [])
      assert_received {:deleted, url}
      assert url =~ "/me/calendars/other-cal/events/event-1"
    end

    test "a meeting with no recorded calendar still uses the integration default", ctx do
      meeting = outlook_meeting(ctx, nil)
      test_pid = self()

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        send(test_pid, {:deleted, url})
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = EventOperations.delete_event("event-1", meeting, [])
      assert_received {:deleted, url}
      assert url =~ "/me/calendars/default-cal/events/event-1"
    end
  end

  describe "a CalDAV booking" do
    test "a CalDAV meeting's reschedule targets its recorded collection" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://cal.example.com",
          calendar_paths: ["/cal/bookings/", "/cal/projects/"],
          default_booking_calendar_id: "/cal/bookings/",
          calendar_list: [
            %{id: "/cal/bookings/", path: "/cal/bookings/", name: "Bookings", selected: true},
            %{id: "/cal/projects/", path: "/cal/projects/", name: "Projects", selected: true}
          ]
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          calendar_integration_id: integration.id,
          calendar_path: "/cal/projects/"
        )

      # Every request reaches one recorder, the HEAD for the ETag and the PUT
      # alike, through the real transport.
      with_scoped_config(:tymeslot, :http_client_module, HTTPClient)
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        send(test_pid, {:dav, conn.method, conn.request_path})

        conn
        |> Conn.put_resp_header("etag", ~s("stored-etag"))
        |> Conn.send_resp(if(conn.method == "HEAD", do: 200, else: 204), "")
      end)

      assert :ok = EventOperations.update_event("booking-uid", @event_data, meeting)
      assert_received {:dav, "PUT", "/cal/projects/booking-uid.ics"}
      refute_received {:dav, _method, "/cal/bookings/" <> _rest}
    end

    test "a meeting whose recorded collection has left the list is not written to the default" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://cal.example.com",
          calendar_paths: ["/cal/bookings/"],
          default_booking_calendar_id: "/cal/bookings/",
          calendar_list: [
            %{id: "/cal/bookings/", path: "/cal/bookings/", name: "Bookings", selected: true}
          ]
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          calendar_integration_id: integration.id,
          calendar_path: "/cal/gone/"
        )

      with_scoped_config(:tymeslot, :http_client_module, HTTPClient)
      test_pid = self()

      # A server that would take any write, so a request reaching the
      # default collection would succeed and only the recorder catches it.
      ReqTest.stub(:tymeslot_http, fn conn ->
        send(test_pid, {:dav, conn.method, conn.request_path})

        conn
        |> Conn.put_resp_header("etag", ~s("stored-etag"))
        |> Conn.send_resp(if(conn.method == "HEAD", do: 200, else: 204), "")
      end)

      assert {:error, :booking_calendar_unavailable} =
               EventOperations.update_event("booking-uid", @event_data, meeting)

      assert {:error, :booking_calendar_unavailable} =
               EventOperations.delete_event("booking-uid", meeting, [])

      refute_received {:dav, _method, _path}
    end
  end

  defp outlook_meeting(%{user: user, integration: integration}, calendar_path) do
    insert(:meeting,
      organizer_user_id: user.id,
      calendar_integration_id: integration.id,
      calendar_path: calendar_path
    )
  end

  defp graph_event(id) do
    %{
      "id" => id,
      "subject" => "Rescheduled",
      "start" => %{"dateTime" => "2026-12-15T10:00:00", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2026-12-15T11:00:00", "timeZone" => "UTC"}
    }
  end
end
