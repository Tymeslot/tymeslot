defmodule Tymeslot.Integrations.Calendar.Outlook.OAuthHelperTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.OAuthHelper
  alias Tymeslot.Integrations.Shared.OAuth.State
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Mox

  setup :verify_on_exit!

  # Pinned as literals rather than read from `MicrosoftConfig`, so a change to
  # what a connection asks Microsoft for fails here first.
  @own_scope "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/User.Read offline_access openid profile email"
  @shared_scope "#{@own_scope} https://graph.microsoft.com/Calendars.ReadWrite.Shared"

  setup do
    with_scoped_config(:tymeslot, :outlook_oauth,
      client_id: "outlook-id",
      client_secret: "outlook-secret",
      state_secret: "outlook-state"
    )
  end

  describe "authorization_url/2 and /3" do
    test "generates valid Outlook OAuth URL" do
      url = OAuthHelper.authorization_url(1, "http://uri")
      assert url =~ "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
      assert url =~ "client_id=outlook-id"
      assert url =~ "scope=https%3A%2F%2Fgraph.microsoft.com%2FCalendars.ReadWrite"
    end

    test "a new connection asks for the account's own calendars only" do
      query = 1 |> OAuthHelper.authorization_url("http://uri") |> query()

      assert query["scope"] == @own_scope
      refute query["scope"] =~ "Calendars.ReadWrite.Shared"
      assert {:ok, %{scope: nil}} = State.verify(query["state"], :microsoft, 1)
    end

    test "a flow given a scope asks for it, and its state carries it to the exchange" do
      query =
        1
        |> OAuthHelper.authorization_url("http://uri",
          scope: @shared_scope,
          pkce: %{nonce: "nonce", code_challenge: "challenge"}
        )
        |> query()

      assert query["scope"] == @shared_scope

      assert {:ok, %{scope: scope}} = State.verify(query["state"], :microsoft, 1)
      assert scope == @shared_scope
    end

    test "accepts options for login_hint" do
      url = OAuthHelper.authorization_url(1, "http://uri", login_hint: "user@example.com")
      assert url =~ "login_hint=user%40example.com"
    end
  end

  describe "handle_callback/3" do
    test "creates new integration and performs discovery" do
      user = insert(:user)
      insert(:profile, user: user)
      state = %{user_id: user.id, integration_id: nil}

      expect_token_response("at-123", "rt-123")

      # Mock Outlook API for discovery
      expect(OutlookCalendarAPIMock, :list_calendars, fn _client ->
        {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
      end)

      assert {:ok, integration} = OAuthHelper.handle_callback("code", "http://uri", state)
      assert integration.user_id == user.id
      assert integration.provider == "outlook"

      # The initial delta baseline is seeded by the worker, not inline: the
      # integration lands with a nil `graph_delta_link` and the enqueued job
      # bootstraps it (and registers the Graph subscription) on its first run.
      assert is_nil(integration.graph_delta_link)

      assert_enqueued(
        worker: RefreshOutlookCalendarWorker,
        args: %{"calendar_integration_id" => integration.id}
      )

      integration =
        CalendarIntegrationSchema.decrypt_credentials(integration)

      assert integration.access_token == "at-123"
    end

    # The sync failed on the tokens the reconnect replaced, so its backoff has
    # nothing left to wait for.
    test "brings a sync waiting to retry forward" do
      user = insert(:user)
      insert(:profile, user: user)

      existing =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          provider_account_id: "outlook-retrying",
          # The grant is unchanged, so the reconnect does not relist calendars.
          oauth_scope: "Calendars.ReadWrite",
          calendar_list: [%{"id" => "cal1", "name" => "Primary", "selected" => true}]
        )

      retrying =
        %{"calendar_integration_id" => existing.id}
        |> RefreshOutlookCalendarWorker.new()
        |> Changeset.change(
          state: "retryable",
          attempt: 1,
          scheduled_at: DateTime.add(DateTime.utc_now(), 240, :second)
        )
        |> Repo.insert!()

      state = %{user_id: user.id, integration_id: existing.id}
      expect_token_response("new-at", "new-rt", id_token("outlook-retrying"))

      assert {:ok, _reconnected} = OAuthHelper.handle_callback("code", "http://uri", state)

      %{scheduled_at: scheduled_at} = Repo.reload!(retrying)
      assert DateTime.before?(scheduled_at, DateTime.add(DateTime.utc_now(), 5, :second))
    end

    test "handles 3-tuple error from discovery without crashing" do
      user = insert(:user)
      insert(:profile, user: user)
      state = %{user_id: user.id, integration_id: nil}

      expect_token_response("at-ok", "rt-ok")

      # Discovery returns a 3-tuple error (as real providers do on 401/403)
      expect(OutlookCalendarAPIMock, :list_calendars, fn _client ->
        {:error, :unauthorized, "Token expired or invalid"}
      end)

      # Should still succeed — discovery failure is non-fatal
      assert {:ok, integration} = OAuthHelper.handle_callback("code", "http://uri", state)
      assert integration.provider == "outlook"
    end
  end

  # The token exchange is the only HTTP call `handle_callback/3` makes — calendar
  # discovery goes through `OutlookCalendarAPIMock`, and the initial delta fetch
  # is the enqueued worker's job, not the callback's.
  # A sync that kept failing pauses the integration, and a paused calendar
  # gives up its place as the primary. Reconnecting reactivates it, and a user
  # with no other calendar has to get it back as the primary too.
  describe "handle_callback/3 asking for shared calendars" do
    setup do
      user = insert(:user)
      insert(:profile, user: user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          provider_account_id: "outlook-oid",
          oauth_scope: "Calendars.ReadWrite",
          calendar_list: [%{"id" => "cal1", "name" => "Calendar", "selected" => true}]
        )

      %{
        integration: integration,
        flow: %{
          user_id: user.id,
          integration_id: integration.id,
          scope: @shared_scope
        }
      }
    end

    test "names the flow's scope in the code exchange", %{flow: flow} do
      granted = "Calendars.ReadWrite Calendars.ReadWrite.Shared"

      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
        assert URI.decode_query(body)["scope"] == @shared_scope
        token_response(%{"scope" => granted, "id_token" => id_token("outlook-oid")})
      end)

      expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
        {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
      end)

      assert {:ok, upgraded} = OAuthHelper.handle_callback("code", "http://uri", flow)
      assert upgraded.oauth_scope == granted
    end

    test "keeps the new tokens but reports shared calendars not granted", %{
      flow: flow,
      integration: integration
    } do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        token_response(%{
          "access_token" => "at-renewed",
          "scope" => "Calendars.ReadWrite",
          "id_token" => id_token("outlook-oid")
        })
      end)

      assert {:error, :shared_calendars_not_granted} =
               OAuthHelper.handle_callback("code", "http://uri", flow)

      reloaded = integration |> Repo.reload!() |> CalendarIntegrationSchema.decrypt_credentials()
      assert reloaded.access_token == "at-renewed"
      assert reloaded.oauth_scope == "Calendars.ReadWrite"
    end
  end

  describe "handle_callback/3 reconnecting a paused integration" do
    test "makes it the primary again when the user has none" do
      user = insert(:user)
      profile = insert(:profile, user: user)

      paused =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          provider_account_id: "outlook-oid-paused",
          oauth_scope: "Calendars.ReadWrite",
          is_active: false,
          calendar_list: [%{"id" => "cal1", "name" => "Calendar", "selected" => true}]
        )

      state = %{user_id: user.id, integration_id: paused.id}
      expect_token_response("at-new", "rt-new", id_token("outlook-oid-paused"))

      assert {:ok, reconnected} = OAuthHelper.handle_callback("code", "http://uri", state)
      assert {reconnected.id, reconnected.is_active} == {paused.id, true}

      assert Repo.reload!(profile).primary_calendar_integration_id == paused.id
    end
  end

  defp expect_token_response(access_token, refresh_token, id_token \\ nil) do
    tokens = %{
      "access_token" => access_token,
      "refresh_token" => refresh_token,
      "expires_in" => 3600,
      "scope" => "Calendars.ReadWrite"
    }

    body = if id_token, do: Map.put(tokens, "id_token", id_token), else: tokens

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok, %{status: 200, body: Jason.encode!(body)}}
    end)
  end

  defp id_token(oid) do
    payload =
      Base.url_encode64(Jason.encode!(%{"oid" => oid, "email" => "a@example.com"}),
        padding: false
      )

    "#{Base.url_encode64("{}", padding: false)}.#{payload}.#{Base.url_encode64("sig", padding: false)}"
  end

  describe "token operations" do
    # Microsoft may answer without `refresh_token` or `scope`. The requested
    # scope is then the recorded one, otherwise the integration would be
    # stored as having no permissions at all.
    test "exchange_code_for_tokens falls back to the requested scope when the response omits it" do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
        assert URI.decode_query(body)["scope"] == @own_scope
        token_response(%{})
      end)

      assert {:ok, tokens} = OAuthHelper.exchange_code_for_tokens("code", "uri")
      assert tokens.access_token == "at"
      assert is_nil(tokens.refresh_token)
      assert tokens.scope == @own_scope
      refute tokens.scope =~ "Calendars.ReadWrite.Shared"
    end

    test "the fallback is the scope the flow asked for, so shared calendars are not assumed" do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        token_response(%{})
      end)

      assert {:ok, %{scope: scope}} =
               OAuthHelper.exchange_code_for_tokens("code", "uri",
                 scope: @shared_scope
               )

      assert scope == @shared_scope
    end
  end

  defp token_response(fields) do
    {:ok,
     %{
       status: 200,
       body: Jason.encode!(Map.merge(%{"access_token" => "at", "expires_in" => 3600}, fields))
     }}
  end

  defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
end
