defmodule Tymeslot.Integrations.Calendar.WriteUnauthorizedFlagTest do
  @moduledoc """
  A booking write the calendar provider refused as unauthorised flags the
  integration it went to, and the flag is counted under its own cause.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Test.TelemetryCapture

  test "flags the meeting's integration and counts it as an unauthorised write" do
    ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        needs_reauth: false,
        is_active: true,
        default_booking_calendar_id: "primary"
      )

    meeting =
      insert(:meeting, organizer_user_id: user.id, calendar_integration_id: integration.id)

    assert :ok = Management.flag_write_unauthorized(meeting)

    assert Repo.reload!(integration).needs_reauth

    assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                     %{kind: :calendar, provider: :google, cause: :write_unauthorized}}
  end

  test "counts nothing for a meeting with no integration to flag" do
    ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
    user = insert(:user)
    meeting = insert(:meeting, organizer_user_id: user.id)

    assert :ok = Management.flag_write_unauthorized(meeting)

    refute_received {[:tymeslot, :integration, :reauth_required], ^ref, _, _}
  end
end
