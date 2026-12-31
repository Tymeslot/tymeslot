defmodule TymeslotWeb.Dashboard.CalendarMessagesTest do
  @moduledoc """
  `DashboardLive` hands its calendar messages to `CalendarMessages`, which
  routes each to the calendar on screen and answers `:unhandled` for any
  other message, which the LiveView then ignores.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :live

  import TymeslotWeb.CalendarSurfaceHelpers, only: [owner: 1]

  alias TymeslotWeb.Dashboard.Calendar.CalendarSurface
  alias TymeslotWeb.Dashboard.CalendarEditMessages
  alias TymeslotWeb.Dashboard.CalendarMessages

  @new_surface %{assigns: %{live_action: :calendar}}

  describe "handle_info/2" do
    test "leaves a message it does not handle to the LiveView" do
      for message <- [
            :tick,
            :calendar_sync_flash,
            :reset_calendar_sync,
            {:create_event_result, {:ok, %{}}},
            {:delete_event_result, {:ok, %{}}},
            {:execute_delete_event, %{}}
          ] do
        assert CalendarMessages.handle_info(message, @new_surface) == :unhandled
      end

      refute_received {:phoenix, :send_update, _update}
    end

    test "a create's result goes to the calendar with its draft" do
      result = {:error, %{reason: :timeout, retry: :not_queued}}

      assert CalendarMessages.handle_info(
               {:calendar_create_result, {"d3", "Lunch"}, result},
               @new_surface
             ) ==
               {:noreply, @new_surface}

      assert_received {:phoenix, :send_update,
                       {{CalendarSurface, "calendar"},
                        %{action: :create_settled, draft: "d3", title: "Lunch", result: ^result}}}
    end

    test "a delete scheduled in another tab still reaches the calendar" do
      message = {:calendar_delete_scheduled, 1, 7, %{id: "event-1"}, :single}

      assert CalendarMessages.handle_info(message, @new_surface) == {:noreply, @new_surface}

      assert_received {:phoenix, :send_update,
                       {{CalendarSurface, "calendar"},
                        %{action: :delete_scheduled, token: 7, scope: :single}}}
    end

    test "a guest's RSVP goes to the calendar on screen" do
      assert CalendarMessages.handle_info({:guest_rsvp_updated, "m1"}, @new_surface) ==
               {:noreply, @new_surface}

      assert_received {:phoenix, :send_update,
                       {{CalendarSurface, "calendar"}, %{action: :refresh_guest_summaries}}}
    end

    test "a message that is not the calendar's is left to the LiveView" do
      assert CalendarMessages.handle_info({:poll_updated, 1}, @new_surface) == :unhandled
      refute_received {:phoenix, :send_update, _update}
    end
  end

  describe "report_messages/1" do
    test "words each kind of failed write for a page without the calendar" do
      for {message, kind, text} <- [
            {{:calendar_create_result, {"d1", "Lunch"}, {:error, %{reason: :timeout}}}, :error,
             "Couldn't add “Lunch”."},
            {{:calendar_create_result, {"d1", "Lunch"}, {:error, %{retry: :queued}}}, :info,
             "“Lunch” is saved here and will reach your calendar at its next sync."},
            {{:booking_move_result, "m1", {:error, :failed_to_update_meeting}}, :error,
             "Tymeslot could not move this booking. Please try again."},
            {{:event_update_result, {:error, [reason: :provider_down]}}, :error,
             "Failed to update event - changes reverted"},
            {{:event_update_result, {:error, [reason: :timeout, retry: :queued]}}, :warning,
             "The change is saved and will sync on the next attempt."},
            {{:event_video_result, {:error, [reason: :missing_meeting_url]}}, :error,
             "The video provider did not return a meeting link"},
            {{:event_move_result, {:error, [reason: :provider_down]}}, :error,
             CalendarEditMessages.move_failed_message(:provider_down)},
            {{:event_move_result, {:error, [reason: :provider_down, series_to: "Private"]}},
             :error, CalendarEditMessages.series_move_failed_message(:provider_down)},
            {{:event_writes_dropped, {:error, {:series_move, 2}}}, :warning,
             "2 changes you made while it was moving were not applied"},
            {{:create_ad_hoc_meeting_result, make_ref(), {:error, :time_conflict}}, :error,
             "This time is no longer available."},
            {{:event_move_result, {:ok, [source: :left_behind]}}, :warning,
             "the original could not be removed"},
            {{:calendar_delete_outcome, {:failed, :forbidden}, false}, :error,
             "Failed to delete event"},
            {{:calendar_delete_outcome, {:queued, :forbidden}, true}, :warning,
             "Attendees have not been notified."},
            {{:calendar_delete_outcome, {:deleted, :cancel_failed}, false}, :error,
             "Event deleted, but meeting cancellation failed."},
            {{:calendar_delete_outcome, {:deleted, :attendees_not_notified}, true}, :warning,
             "Event deleted, but the attendees could not be notified."},
            {{:event_move_result, {:ok, [source: :left_behind, series_to: "Work"]}}, :warning,
             "The series was copied to Work"}
          ] do
        assert [{^kind, said}] = CalendarMessages.report_messages(message)
        assert said =~ text
      end
    end

    test "says what a create that landed leaves to do" do
      created = %{invited: [], warning: "No video link.", reauth_required: true}

      assert [{:info, "Added “Lunch”."}, {:warning, "No video link."}, {:error, reconnect}] =
               CalendarMessages.report_messages(
                 {:calendar_create_result, {"d1", "Lunch"}, {:ok, created}}
               )

      assert reconnect =~ "reconnect"
    end
  end

  describe "in the dashboard" do
    test "a create's result and a stray message leave the calendar running", %{conn: conn} do
      %{conn: conn} = owner(conn)
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")

      send(lv.pid, {:calendar_create_result, {"d1", "Lunch"}, {:error, %{reason: :timeout}}})
      send(lv.pid, :not_a_calendar_message)

      assert render(lv) =~ "calendar-surface"
      assert Process.alive?(lv.pid)
    end
  end
end
