defmodule TymeslotWeb.SlackOAuthControllerTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :slack
  @moduletag :auth

  import Mox
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Phoenix.Flash
  alias Phoenix.Token
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Slack.OAuth
  alias Tymeslot.Slack.SlackIntegrationSchema
  alias TymeslotWeb.Endpoint

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      slack_oauth_available: true,
      slack_client_id: "slack-test-client-id",
      slack_client_secret: "slack-test-client-secret",
      http_client_module: Tymeslot.HTTPClientMock,
      environment: :test
    )

    :ok
  end

  describe "GET /api/slack/oauth/start" do
    test "redirects to slack.com/oauth/v2/authorize with the expected params", %{conn: conn} do
      user = insert(:user)
      user_id = user.id
      conn = conn |> log_in_user(user) |> get(~p"/api/slack/oauth/start")

      target = redirected_to(conn, 302)
      assert String.starts_with?(target, "https://slack.com/oauth/v2/authorize?")

      params = target |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert params["client_id"] == "slack-test-client-id"
      assert params["scope"] =~ "chat:write"
      assert params["redirect_uri"] =~ "/api/slack/oauth/callback"
      # The state is a signed token binding the user the flow was started for.
      assert {:ok, ^user_id} = OAuth.verify_state(params["state"])
    end

    test "redirects unauthenticated requests to the login page", %{conn: conn} do
      conn = get(conn, ~p"/api/slack/oauth/start")
      assert redirected_to(conn) == "/auth/login?redirect_to=%2Fapi%2Fslack%2Foauth%2Fstart"
    end

    test "flashes a friendly message instead of 500ing when OAuth is unavailable",
         %{conn: conn} do
      # No Slack client id / oauth flag — previously raised a 500 in authorize_url/2.
      with_scoped_config(:tymeslot, :slack_oauth_available, false)
      with_scoped_config(:tymeslot, :slack_client_id, nil)

      user = insert(:user)
      conn = conn |> log_in_user(user) |> get(~p"/api/slack/oauth/start")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "not available on this deployment"
    end

    test "rejects before redirecting to Slack when the plan lacks access", %{conn: conn} do
      with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        TymeslotWeb.SlackOAuthControllerTest.DenyAccessChecker
      )

      user = insert(:user)
      conn = conn |> log_in_user(user) |> get(~p"/api/slack/oauth/start")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "plan does not include Slack"
    end

    test "shows the plan message in the visitor's language", %{conn: conn} do
      with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        TymeslotWeb.SlackOAuthControllerTest.DenyAccessChecker
      )

      user = insert(:user)
      conn = conn |> log_in_user(user) |> get(~p"/api/slack/oauth/start?locale=de")

      assert redirected_to(conn) == "/dashboard/automation"

      assert Flash.get(conn.assigns.flash, :error) =~
               "Ihr Tarif enthält keine Slack-Benachrichtigungen"
    end
  end

  describe "GET /api/slack/oauth/callback — success" do
    test "exchanges the code, creates a pending integration, redirects to dashboard",
         %{conn: conn} do
      user = insert(:user)
      state = sign_state(user.id)

      expect(Tymeslot.HTTPClientMock, :post, fn url, body, _headers, _opts ->
        assert url == "https://slack.com/api/oauth.v2.access"
        params = URI.decode_query(body)
        assert params["code"] == "abc123"
        assert params["redirect_uri"] =~ "/api/slack/oauth/callback"

        {:ok,
         %{
           status: 200,
           body:
             ~s({"ok":true,"access_token":"xoxb-real","team":{"id":"T7","name":"Acme"},"authed_user":{"id":"U7"},"scope":"chat:write"})
         }}
      end)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=abc123&state=#{state}")

      target = redirected_to(conn, 302)
      assert target =~ "/dashboard/automation"
      assert target =~ "slack_pending="
      assert Flash.get(conn.assigns.flash, :info) =~ "Slack connected"

      [integration] = Repo.all(SlackIntegrationSchema)
      assert integration.user_id == user.id
      assert integration.app_mode == :oauth
      assert integration.team_id == "T7"
      assert integration.team_name == "Acme"
      assert integration.name == "Acme"
      assert "meeting.created" in integration.events
      assert SlackIntegrationSchema.status(integration) == :pending_oauth
      assert SlackIntegrationSchema.bot_token(integration) == "xoxb-real"
    end
  end

  describe "GET /api/slack/oauth/callback — OAuth switched off mid-flow" do
    test "flashes a message instead of 500ing, and exchanges nothing", %{conn: conn} do
      user = insert(:user)
      state = sign_state(user.id)

      # The operator removed the Slack app credentials after the user left
      # for Slack's authorize page.
      with_scoped_config(:tymeslot, :slack_client_id, nil)
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=abc123&state=#{state}")

      assert redirected_to(conn, 302) == "/dashboard/automation"

      assert Flash.get(conn.assigns.flash, :error) =~ "Slack app install is not available"

      assert Repo.all(SlackIntegrationSchema) == []
    end
  end

  describe "GET /api/slack/oauth/callback — error param" do
    test "shows a cancellation flash and redirects to dashboard", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?error=access_denied")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "cancelled"
      assert Repo.all(SlackIntegrationSchema) == []
    end

    test "shows the cancellation flash in the visitor's language", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?error=access_denied&locale=de")

      assert Flash.get(conn.assigns.flash, :error) == "Slack-Verbindung abgebrochen."
    end

    test "shows a translated generic failure for any other Slack error code", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?error=invalid_scope&locale=de")

      assert Flash.get(conn.assigns.flash, :error) =~
               "Die Slack-Verbindung konnte nicht abgeschlossen werden"
    end
  end

  describe "GET /api/slack/oauth/callback — rate limiting" do
    test "refuses to exchange the code once the callback limit is exhausted", %{conn: conn} do
      user = insert(:user)
      state = sign_state(user.id)
      conn = %{conn | remote_ip: {203, 0, 113, 77}}

      for _attempt <- 1..20 do
        assert :ok = RateLimiter.check(:integration_oauth_callback, "203.0.113.77")
      end

      # No HTTP expectation is set: an exchange with Slack would fail Mox.
      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=abc123&state=#{state}")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "Too many requests"
      assert Repo.all(SlackIntegrationSchema) == []
    end
  end

  describe "GET /api/slack/oauth/callback — invalid state" do
    test "shows an invalid-state flash for a malformed token", %{conn: conn} do
      user = insert(:user)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=c&state=garbage")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "Invalid"
      assert Repo.all(SlackIntegrationSchema) == []
    end

    test "shows an expired-state flash for an old token", %{conn: conn} do
      user = insert(:user)

      expired =
        Token.sign(
          Endpoint,
          "slack_oauth_state",
          user.id,
          signed_at: System.system_time(:second) - 3_600
        )

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=c&state=#{expired}")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "expired"
      assert Repo.all(SlackIntegrationSchema) == []
    end
  end

  describe "GET /api/slack/oauth/callback — user mismatch" do
    test "rejects a state that was signed for a different user", %{conn: conn} do
      user = insert(:user)
      other_user = insert(:user)
      foreign_state = sign_state(other_user.id)

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/api/slack/oauth/callback?code=c&state=#{foreign_state}")

      assert redirected_to(conn) == "/dashboard/automation"
      assert Flash.get(conn.assigns.flash, :error) =~ "did not match your session"
      assert Repo.all(SlackIntegrationSchema) == []
    end
  end

  defp sign_state(user_id) do
    Token.sign(Endpoint, "slack_oauth_state", user_id)
  end
end

defmodule TymeslotWeb.SlackOAuthControllerTest.DenyAccessChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
end
