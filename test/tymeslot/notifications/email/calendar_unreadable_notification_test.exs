defmodule Tymeslot.Notifications.Email.CalendarUnreadableNotificationTest do
  @moduledoc """
  The email job telling an owner that their booking page offers no times,
  because their calendar server will not let one of their calendars be read.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Notifications.Email.IntegrationEmails
  alias Tymeslot.Notifications.EmailHandlers

  @team %{id: "/team/", path: "/team/", name: "Team", selected: true}

  setup :verify_on_exit!

  setup do
    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        calendar_list: [@team],
        reads_refused_calendar_id: "/team/"
      )

    %{user: user, integration: integration}
  end

  test "tells the owner of the calendar", %{user: user, integration: integration} do
    expect(EmailServiceMock, :send_calendar_unreadable_notification, fn to, about, calendar ->
      assert {to.id, about.id} == {user.id, integration.id}
      assert calendar == %{name: "Team", takes_bookings?: false}
      {:ok, "sent"}
    end)

    assert :ok = send_email(integration)
    assert Repo.reload!(integration).reads_refused_told_at
  end

  # Every sync asks for the email until its owner counts as told.
  @tag :capture_log
  test "counts an owner whose address takes no mail as told", %{integration: integration} do
    rejection = {:recipient_rejected, %{reason: "hard bounce"}}

    expect(EmailServiceMock, :send_calendar_unreadable_notification, fn _to, _about, _calendar ->
      {:error, rejection}
    end)

    assert {:error, ^rejection} = send_email(integration)
    assert Repo.reload!(integration).reads_refused_told_at
  end

  @tag :capture_log
  test "returns a failed send as an error, so the job is retried", %{integration: integration} do
    expect(EmailServiceMock, :send_calendar_unreadable_notification, fn _to, _about, _calendar ->
      {:error, :circuit_open}
    end)

    assert {:error, :circuit_open} = send_email(integration)
    refute Repo.reload!(integration).reads_refused_told_at
  end

  for {change, attrs} <- [
        {"the calendar was read again", %{reads_refused_calendar_id: nil}},
        {"another calendar is the refused one", %{reads_refused_calendar_id: "/club/"}},
        {"the calendar was set to show only",
         %{calendar_list: [Map.put(@team, :blocks_availability, false)]}},
        {"the calendar was deselected", %{calendar_list: [%{@team | selected: false}]}},
        {"the integration was switched off", %{is_active: false}}
      ] do
    test "is dropped, as expected, once #{change}", %{integration: integration} do
      integration |> Changeset.change(unquote(Macro.escape(attrs))) |> Repo.update!()

      assert {:discard, reason} = send_email(integration)
      assert IntegrationEmails.expected_discard?(reason)
    end
  end

  test "is dropped, as expected, once the integration is deleted", %{integration: integration} do
    Repo.delete!(integration)

    assert {:discard, reason} = send_email(integration)
    assert IntegrationEmails.expected_discard?(reason)
  end

  defp send_email(integration) do
    EmailHandlers.execute_email_action("send_calendar_unreadable_notification", %{
      "user_id" => integration.user_id,
      "integration_id" => integration.id,
      "calendar_id" => "/team/"
    })
  end
end
