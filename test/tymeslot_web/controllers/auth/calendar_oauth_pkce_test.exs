defmodule TymeslotWeb.CalendarOAuthPkceTest do
  @moduledoc """
  Connecting Outlook Calendar end to end with the real OAuth helper: the
  authorisation URL carries a PKCE challenge and a single-use state, the
  callback redeems the code with the matching verifier, and the same callback
  replayed connects nothing; and an existing connection upgraded to reach the
  calendars shared with its account.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  import Mox
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Phoenix.Flash
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.OAuthHelper
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Repo
  alias Tymeslot.Test.LogCapture

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      outlook_calendar_oauth_helper: OAuthHelper,
      outlook_oauth: [
        client_id: "outlook-client",
        client_secret: "outlook-secret",
        state_secret: "outlook-state-secret"
      ]
    )

    user = insert(:user)
    insert(:profile, user: user)
    %{user: user}
  end

  test "redeems the code with the flow's verifier, and only once", %{conn: conn, user: user} do
    {:ok, url} = Calendar.initiate_oauth(:outlook, user.id, recent_auth(user.id))
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert query["code_challenge_method"] == "S256"
    challenge = query["code_challenge"]

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
      verifier = URI.decode_query(body)["code_verifier"]
      assert Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) == challenge

      {:ok,
       %Req.Response{
         status: 200,
         body: ~s({"access_token":"at","refresh_token":"rt","expires_in":3600})
       }}
    end)

    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
    end)

    conn = log_in_user(conn, user)
    params = %{"code" => "code", "state" => query["state"]}

    first = get(conn, ~p"/auth/outlook/calendar/callback", params)
    assert Flash.get(first.assigns.flash, :info) =~ "Outlook Calendar connected successfully"

    # The same callback again: the state's flow is spent, so no second token
    # request is made (the single expectation above) and nothing is connected.
    LogCapture.attach()
    replay = get(conn, ~p"/auth/outlook/calendar/callback", params)
    assert Flash.get(replay.assigns.flash, :error) =~ "Failed to connect Outlook Calendar"

    # Expected now and then (a reloaded callback, a connect started before a
    # deploy), so it is a warning, not an error that pages someone.
    assert %{level: :warning} = LogCapture.await_log("OAuth callback for a spent or expired flow")

    assert [_one] = Repo.all(CalendarIntegrationSchema)
  end

  # An Outlook connection without shared calendars keeps booking as it is;
  # its Upgrade reauthorises that same integration, and the fresh consent's
  # grant is what it records.
  test "upgrading an Outlook connection records the shared calendars grant", %{
    conn: conn,
    user: user
  } do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        base_url: "https://graph.microsoft.com/v1.0",
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        provider_account_id: "outlook-oid",
        default_booking_calendar_id: "projects",
        calendar_list: [
          %{"id" => "cal1", "name" => "Calendar", "selected" => false},
          %{
            "id" => "projects",
            "name" => "Projects",
            "selected" => true,
            "blocks_availability" => false
          }
        ]
      )

    meeting_type =
      insert(:meeting_type,
        user: user,
        calendar_integration_id: integration.id,
        target_calendar_id: "projects"
      )

    assert Calendar.needs_scope_upgrade?(integration)

    {:ok, url} = Calendar.initiate_scope_upgrade(user.id, integration.id, recent_auth(user.id))
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    granted =
      "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/Calendars.ReadWrite.Shared offline_access"

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
      assert URI.decode_query(body)["scope"] == MicrosoftConfig.calendar_scope()

      {:ok,
       %Req.Response{
         status: 200,
         body:
           Jason.encode!(%{
             "access_token" => "at",
             "refresh_token" => "rt",
             "expires_in" => 3600,
             "scope" => granted,
             "id_token" => id_token("outlook-oid")
           })
       }}
    end)

    # The wider grant is read straight away: the calendars it makes reachable
    # are listed, not selected, and the host's own choices, none of them what
    # a fresh discovery gives, stand.
    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok,
       [
         %{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true},
         %{"id" => "projects", "name" => "Projects", "canEdit" => true},
         %{"id" => "shared1", "name" => "Calendar", "canEdit" => true}
       ]}
    end)

    conn = log_in_user(conn, user)

    callback =
      get(conn, ~p"/auth/outlook/calendar/callback", %{
        "code" => "code",
        "state" => query["state"]
      })

    assert Flash.get(callback.assigns.flash, :info) =~ "Outlook Calendar connected successfully"

    assert [upgraded] = Repo.all(CalendarIntegrationSchema)
    assert upgraded.id == integration.id
    assert upgraded.oauth_scope == granted

    assert Map.new(upgraded.calendar_list, &{&1.id, {&1.selected, &1.blocks_availability}}) ==
             %{
               "cal1" => {false, true},
               "projects" => {true, false},
               "shared1" => {false, true}
             }

    assert upgraded.default_booking_calendar_id == "projects"
    assert Repo.reload!(meeting_type).target_calendar_id == "projects"
    refute Calendar.needs_scope_upgrade?(upgraded)
  end

  test "an upgrade Microsoft answers without shared calendars says so, and stays offered", %{
    conn: conn,
    user: user
  } do
    own_only = "https://graph.microsoft.com/Calendars.ReadWrite offline_access"

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        base_url: "https://graph.microsoft.com/v1.0",
        oauth_scope: own_only,
        provider_account_id: "outlook-oid",
        calendar_list: [%{"id" => "cal1", "name" => "Calendar", "selected" => true}]
      )

    {:ok, url} = Calendar.initiate_scope_upgrade(user.id, integration.id, recent_auth(user.id))
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok,
       %Req.Response{
         status: 200,
         body:
           Jason.encode!(%{
             "access_token" => "at",
             "refresh_token" => "rt",
             "expires_in" => 3600,
             "scope" => own_only,
             "id_token" =>
               id_token("outlook-oid", %{"tid" => "72f988bf-86f1-41af-91ab-2d7cd011db47"})
           })
       }}
    end)

    callback =
      conn
      |> log_in_user(user)
      |> get(~p"/auth/outlook/calendar/callback", %{"code" => "code", "state" => query["state"]})

    assert Flash.get(callback.assigns.flash, :error) ==
             "Microsoft did not grant access to shared calendars. Your organisation's administrator may need to approve it."

    refute Flash.get(callback.assigns.flash, :info)
    assert Calendar.needs_scope_upgrade?(Repo.reload!(integration))
  end

  # Microsoft answered a personal account's upgrade exactly so in a live
  # check: the scope without `Calendars.ReadWrite.Shared`.
  test "an upgrade on a personal Microsoft account says it is not offered, and is withdrawn", %{
    conn: conn,
    user: user
  } do
    own_only = "https://graph.microsoft.com/Calendars.ReadWrite offline_access"

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        base_url: "https://graph.microsoft.com/v1.0",
        oauth_scope: own_only,
        provider_account_id: "00000000-0000-0000-e843-000000000001",
        calendar_list: [%{"id" => "cal1", "name" => "Calendar", "selected" => true}]
      )

    assert Calendar.needs_scope_upgrade?(integration)

    {:ok, url} = Calendar.initiate_scope_upgrade(user.id, integration.id, recent_auth(user.id))
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok,
       %Req.Response{
         status: 200,
         body:
           Jason.encode!(%{
             "access_token" => "at",
             "refresh_token" => "rt",
             "expires_in" => 3600,
             "scope" =>
               "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/User.Read openid profile email https://graph.microsoft.com/Calendars.Read https://graph.microsoft.com/Calendars.ReadBasic",
             "id_token" =>
               id_token("00000000-0000-0000-e843-000000000001", %{
                 "tid" => "9188040d-6c67-4c5b-b112-36a304b66dad"
               })
           })
       }}
    end)

    # Microsoft reports a scope the connection had not recorded, so its
    # calendars are listed again.
    stub(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
    end)

    callback =
      conn
      |> log_in_user(user)
      |> get(~p"/auth/outlook/calendar/callback", %{"code" => "code", "state" => query["state"]})

    assert Flash.get(callback.assigns.flash, :error) ==
             "Microsoft does not grant personal accounts the permission for shared calendars. Your calendar stays connected as before."

    reloaded = Repo.reload!(integration)
    assert reloaded.provider_tenant_id == "9188040d-6c67-4c5b-b112-36a304b66dad"
    refute Calendar.needs_scope_upgrade?(reloaded)
  end

  defp id_token(oid, claims \\ %{}) do
    payload = Base.url_encode64(Jason.encode!(Map.put(claims, "oid", oid)), padding: false)

    "#{Base.url_encode64("{}", padding: false)}.#{payload}.#{Base.url_encode64("sig", padding: false)}"
  end
end
