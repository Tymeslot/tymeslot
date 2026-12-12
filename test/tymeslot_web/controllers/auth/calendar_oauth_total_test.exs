defmodule TymeslotWeb.CalendarOAuthTotalTest do
  @moduledoc """
  A host at their total of calendar integrations who returns from Google's
  consent screen with a calendar account not yet connected is sent back to the
  calendars tab with the reason, and nothing is stored. Reconnecting an
  account already connected is not a new integration and still goes through.
  """

  # The token exchange is replaced with :meck, which is global.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :security
  @moduletag sync: [:meck, :app_env]

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.OAuthFlowHelpers

  alias Phoenix.Flash
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Shared.OAuth.GoogleOAuthHelper
  alias Tymeslot.Repo

  @state_secret "test_google_state_secret"

  setup :verify_on_exit!

  setup do
    original = Application.get_env(:tymeslot, :google_oauth)

    Application.put_env(
      :tymeslot,
      :google_oauth,
      Keyword.merge(original || [], state_secret: @state_secret)
    )

    :meck.new(GoogleOAuthHelper, [:passthrough, :no_link])

    on_exit(fn ->
      :meck.unload(GoogleOAuthHelper)

      if is_nil(original),
        do: Application.delete_env(:tymeslot, :google_oauth),
        else: Application.put_env(:tymeslot, :google_oauth, original)
    end)

    with_scoped_config(:tymeslot, :account_totals, calendar_integrations: 1)

    user = insert(:user)
    insert(:profile, user: user)

    held =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        provider_account_id: "sub-1",
        is_active: true
      )

    %{user: user, held: held}
  end

  defp callback(conn, user, account_id) do
    :meck.expect(GoogleOAuthHelper, :exchange_code_for_tokens, fn "code", _uri, _opts ->
      {:ok,
       %{
         access_token: "new-access",
         refresh_token: "new-refresh",
         expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
         scope: "https://www.googleapis.com/auth/calendar",
         provider_account_id: account_id,
         provider_account_email: "#{account_id}@example.com"
       }}
    end)

    stub(GoogleCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "work", "summary" => "Work", "primary" => true, "selected" => true}]}
    end)

    conn
    |> log_in_user(user)
    |> get(~p"/auth/google/calendar/callback", %{
      "code" => "code",
      "state" => flow_state(user.id, :google, @state_secret)
    })
  end

  defp integration_ids(user),
    do:
      Repo.all(
        from(ci in CalendarIntegrationSchema, where: ci.user_id == ^user.id, select: ci.id)
      )

  test "a new calendar account past the total is refused with the reason and stores nothing", %{
    conn: conn,
    user: user,
    held: held
  } do
    conn = callback(conn, user, "sub-2")

    assert redirected_to(conn) == "/dashboard/integrations?tab=calendars"

    assert Flash.get(conn.assigns.flash, :error) =~
             "An account can have at most 1 calendar integration, and you have reached that."

    assert integration_ids(user) == [held.id]
  end

  test "reconnecting the account already held is not a new integration", %{
    conn: conn,
    user: user,
    held: held
  } do
    conn = callback(conn, user, "sub-1")

    assert redirected_to(conn) == "/dashboard"
    assert Flash.get(conn.assigns.flash, :error) == nil
    assert integration_ids(user) == [held.id]
  end
end
