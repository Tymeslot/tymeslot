defmodule Tymeslot.Meetings.CalendarEventSyncReauthTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :integration

  import Mox
  import Tymeslot.WorkerTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries

  setup :verify_on_exit!

  describe "update/2 on a connection the calendar no longer authorises" do
    test "flags the integration for reconnection" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario(provider: "google")

      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _ctx ->
        {:error, :unauthorized}
      end)

      assert {:error, :unauthorized} = CalendarEventSync.update(meeting.id, 1)
      assert Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth
    end
  end

  test "an event recreated by an update names the calendar that refused it" do
    %{integration: integration, meeting: meeting, user: user} =
      setup_calendar_scenario(provider: "google")

    other = insert(:calendar_integration, user: user, provider: "outlook")

    expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _ctx ->
      {:error, :not_found}
    end)

    expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
      {:error, {:unauthorized, sent_to(other)}}
    end)

    assert {:error, :unauthorized} = CalendarEventSync.update(meeting.id, 1)
    assert Repo.reload!(other).needs_reauth
    refute Repo.reload!(integration).needs_reauth
  end

  describe "a password calendar whose server refuses the login" do
    test "an update is to be retried and leaves the integration unflagged" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _ctx ->
        {:error, :unauthorized}
      end)

      assert {:error, :login_refused} = CalendarEventSync.update(meeting.id, 1)
      refute Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth
    end

    test "so is a delete" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()
      {:ok, _cancelled} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})

      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _ctx, _opts ->
        {:error, :unauthorized}
      end)

      assert {:error, :login_refused} = CalendarEventSync.delete(meeting.id, 1)
      refute Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth
    end
  end
end
