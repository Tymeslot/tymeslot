defmodule Tymeslot.CalendarGrid.BookingCopyTest do
  @moduledoc """
  Deleting the calendar copy of a booking: the booking it was the copy of is
  cancelled once the provider has deleted the event, and left alone when the
  event is still on the calendar. A delete of one occurrence of a CalDAV
  series answers with the document the rest of the series now lives in.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalendarGrid.BookingCopy
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  @series String.replace(
            """
            BEGIN:VCALENDAR
            VERSION:2.0
            PRODID:-//Example Corp//Calendar 1.0//EN
            BEGIN:VEVENT
            UID:weekly-sync@example.com
            DTSTAMP:20260101T090000Z
            DTSTART;TZID=Europe/Berlin:20260105T100000
            DURATION:PT30M
            RRULE:FREQ=WEEKLY
            SUMMARY:Weekly sync
            END:VEVENT
            END:VCALENDAR
            """,
            ~r/\r?\n/,
            "\r\n"
          )

  describe "delete_event_and_reconcile/4" do
    setup do
      TestMocks.setup_email_mocks()
      %{integration: insert(:calendar_integration)}
    end

    test "cancels the linked meeting and reports its attendee", %{integration: integration} do
      user_id = integration.user_id

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "prov-linked",
          attendee_email: "guest@example.com"
        )

      expect(Tymeslot.CalendarMock, :delete_event, fn "uid-linked",
                                                      {_integration_id, ^user_id},
                                                      [
                                                        missing: :error,
                                                        provider_event_id: "prov-linked"
                                                      ] ->
        :ok
      end)

      assert {:ok, result} =
               BookingCopy.delete_event_and_reconcile(
                 "uid-linked",
                 "prov-linked",
                 {integration.id, user_id},
                 provider_event_id: "prov-linked"
               )

      assert result == %{
               uid: "uid-linked",
               integration_id: integration.id,
               reconcile_result: :ok,
               meeting_attendee_email: "guest@example.com"
             }

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.status == :cancelled
      assert updated.calendar_sync_status == :externally_deleted
    end

    test "reconciles an event the calendar no longer has, marked already gone", %{
      integration: integration
    } do
      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "prov-gone",
          attendee_email: "guest@example.com"
        )

      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
        {:error, :not_found}
      end)

      # The 404 is confirmed against the account before the booking goes.
      expect(Tymeslot.CalendarMock, :fetch_event, fn ref, _context ->
        send(self(), {:looked_up, ref})
        {:error, :not_found}
      end)

      assert {:ok, result} =
               BookingCopy.delete_event_and_reconcile(
                 "uid-gone",
                 "prov-gone",
                 {integration.id, integration.user_id},
                 provider_event_id: "prov-gone",
                 calendar_id: "cal-gone"
               )

      assert_received {:looked_up,
                       %{uid: "uid-gone", provider_event_id: "prov-gone", calendar_id: "cal-gone"}}

      assert %{already_gone: true, reconcile_result: :ok} = result

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert {updated.status, updated.calendar_sync_status} == {:cancelled, :externally_deleted}
    end

    test "omits the attendee when no meeting is linked", %{integration: integration} do
      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts -> :ok end)

      assert {:ok, result} =
               BookingCopy.delete_event_and_reconcile(
                 "uid-free",
                 nil,
                 {integration.id, integration.user_id},
                 []
               )

      assert result == %{uid: "uid-free", integration_id: integration.id, reconcile_result: :ok}
    end

    test "takes a 404 at its word when the provider cannot look the event up", %{
      integration: integration
    } do
      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
        {:error, :not_found}
      end)

      expect(Tymeslot.CalendarMock, :fetch_event, fn _ref, _context -> {:error, :unsupported} end)

      assert {:ok, %{already_gone: true}} =
               BookingCopy.delete_event_and_reconcile(
                 "uid-unsupported",
                 nil,
                 {integration.id, integration.user_id},
                 []
               )
    end

    # A 404 says only that nothing was at the address the delete used: an
    # event the account still has, or whose absence could not be checked, is
    # not gone, and its booking stands.
    for {lookup, reason} <- [
          {{:ok, [:found_elsewhere]}, :not_found},
          {{:error, :network_error}, {:unconfirmed, :network_error}}
        ] do
      test "leaves the linked meeting alone when the 404's lookup answers #{inspect(lookup)}",
           %{integration: integration} do
        meeting =
          insert(:meeting,
            calendar_integration_id: integration.id,
            provider_event_id: "prov-elsewhere"
          )

        expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
          {:error, :not_found}
        end)

        expect(Tymeslot.CalendarMock, :fetch_event, fn _ref, _context -> unquote(lookup) end)

        assert {:error, unquote(reason)} =
                 BookingCopy.delete_event_and_reconcile(
                   "uid-elsewhere",
                   "prov-elsewhere",
                   {integration.id, integration.user_id},
                   provider_event_id: "prov-elsewhere"
                 )

        {:ok, unchanged} = MeetingQueries.get_meeting(meeting.id)
        assert unchanged.status == meeting.status
        assert unchanged.calendar_sync_status == nil
      end
    end

    # A calendar that is gone from the integration is not an event that is
    # gone from the calendar: its bookings stand.
    for reason <- [:unauthorized, :no_calendar_integration] do
      test "leaves the linked meeting alone when the delete fails with #{reason}", %{
        integration: integration
      } do
        meeting =
          insert(:meeting,
            calendar_integration_id: integration.id,
            provider_event_id: "prov-kept"
          )

        expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
          {:error, unquote(reason)}
        end)

        assert {:error, unquote(reason)} =
                 BookingCopy.delete_event_and_reconcile(
                   "uid-kept",
                   "prov-kept",
                   {integration.id, integration.user_id},
                   []
                 )

        {:ok, unchanged} = MeetingQueries.get_meeting(meeting.id)
        assert unchanged.status == meeting.status
        assert unchanged.calendar_sync_status == nil
      end
    end
  end

  describe "delete_event_and_reconcile/4 on a CalDAV series' occurrence" do
    setup do
      with_scoped_config(:tymeslot, :calendar_module, Operations)

      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://caldav.example.com",
          calendar_paths: ["/cal/"]
        )

      %{user: user, integration: integration}
    end

    test "answers with the series' new document", %{user: user, integration: integration} do
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :put, fn url, body, _headers, _opts ->
        send(test_pid, {:put, url, body})
        {:ok, %Req.Response{status: 204, body: "", headers: %{}}}
      end)

      occurrence = %{
        href: "/cal/weekly-sync.ics",
        key: "20260119T100000",
        timezone: "Europe/Berlin",
        document: @series,
        etag: "\"etag-1\""
      }

      assert {:ok, result} =
               BookingCopy.delete_event_and_reconcile(
                 "weekly-sync@example.com",
                 "/cal/weekly-sync.ics",
                 {integration.id, user.id},
                 occurrence: occurrence,
                 provider_event_id: "/cal/weekly-sync.ics"
               )

      assert_received {:put, "https://caldav.example.com/cal/weekly-sync.ics", body}
      assert result.document == body
      assert body =~ "EXDATE;TZID=Europe/Berlin:20260119T100000"
      assert result.uid == "weekly-sync@example.com"
      assert result.integration_id == integration.id
    end
  end
end
