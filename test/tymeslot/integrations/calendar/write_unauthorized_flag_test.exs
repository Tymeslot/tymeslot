defmodule Tymeslot.Integrations.Calendar.WriteUnauthorizedFlagTest do
  @moduledoc """
  A booking write an OAuth calendar refused as unauthorised flags the
  integration it went to, and the flag is counted under its own cause. A
  password calendar's refused login flags nothing: its server may accept it
  again, and the sync worker is the one to decide.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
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

    assert :unauthorized = Management.settle_refused_write(meeting)

    assert %{needs_reauth: true, writes_refused_at: %DateTime{}} = Repo.reload!(integration)

    assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                     %{kind: :calendar, provider: :google, cause: :write_unauthorized}}
  end

  for provider <- ["caldav", "nextcloud", "exchange"] do
    test "#{provider}: a refused login is to be retried, neither flagged nor counted" do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
      user = insert(:user)

      integration = insert(:calendar_integration, user: user, provider: unquote(provider))

      meeting =
        insert(:meeting, organizer_user_id: user.id, calendar_integration_id: integration.id)

      assert :login_refused = Management.settle_refused_write(meeting)

      refute Repo.reload!(integration).needs_reauth
      assert {:error, :not_found} = IntegrationHealthStateQueries.get(:calendar, integration.id)
      refute_received {[:tymeslot, :integration, :reauth_required], ^ref, _, _}
    end
  end

  test "counts nothing for a meeting with no integration to flag" do
    ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
    user = insert(:user)
    meeting = insert(:meeting, organizer_user_id: user.id)

    assert :unauthorized = Management.settle_refused_write(meeting)

    refute_received {[:tymeslot, :integration, :reauth_required], ^ref, _, _}
  end
end
