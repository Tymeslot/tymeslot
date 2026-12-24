defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingGoogleTest do
  @moduledoc """
  An organiser sends booking emails from their Google account: choosing it in
  the settings, what the page says before sending them to Google, and the way
  back. The page's states are covered by `EmailSendingMicrosoftTest`.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :emails

  import Phoenix.LiveViewTest
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [authorise_params: 1, stub_provider: 1]

  alias Phoenix.Flash
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Repo

  @send_scope "https://www.googleapis.com/auth/gmail.send"

  setup :offer_google_sending
  setup :setup_custom_sender_dashboard_user

  test "connects an account from the settings page and returns to it sending",
       %{conn: conn, user: user} do
    stub_google("openid #{@send_scope}")
    {:ok, view, _html} = open_smtp_settings(conn)

    # Google's rules want this said where the access is asked for.
    choose(view, "google")
    assert has_element?(view, "#google-sending #google-limited-use", "Limited Use requirements")

    conn = connect_google(conn, view)

    assert redirected_to(conn) == "/dashboard/settings#email-sending-settings"

    assert Flash.get(conn.assigns.flash, :info) ==
             "Google account connected. Your scheduling emails are now sent from holly@gmail.com."

    {:ok, view, _html} = conn |> recycle() |> live(~p"/dashboard/settings")
    assert has_element?(view, "#smtp-status[data-state='enabled']")
    assert has_element?(view, "#google-connect", "Connect again")

    assert {:ok, %Sender{method: :google}} =
             EmailSending.resolve_booking_sender(%{organizer_user_id: user.id})
  end

  test "a permission left unticked says which box to tick", %{conn: conn, user: user} do
    stub_google("openid email")
    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "google")

    conn = connect_google(conn, view)

    assert Flash.get(conn.assigns.flash, :error) =~ "tick the box"
    assert Repo.get_by(SendingIdentitySchema, user_id: user.id) == nil
  end

  test "an account at its sending limit says the limit lifts by itself",
       %{conn: conn, user: user} do
    stub_google("openid #{@send_scope}", fn conn ->
      conn
      |> Conn.put_status(429)
      |> ReqTest.json(%{
        "error" => %{"message" => "User-rate limit exceeded.  (Mail sending)"}
      })
    end)

    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "google")

    conn = connect_google(conn, view)

    assert Flash.get(conn.assigns.flash, :error) =~
             "Your Google account has reached its sending limit."

    assert Repo.get_by(SendingIdentitySchema, user_id: user.id) == nil
  end

  test "shows each account the instance offers, and only those", %{conn: conn} do
    {:ok, view, _html} = open_smtp_settings(conn)
    assert has_element?(view, "#sending-method-google", "Google account")
    refute has_element?(view, "#sending-method-microsoft")

    offer_microsoft_sending()
    {:ok, view, _html} = open_smtp_settings(conn)
    assert has_element?(view, "#sending-method-google")

    choose(view, "microsoft")
    assert has_element?(view, "#microsoft-connect", "Connect Microsoft account")
    refute has_element?(view, "#google-limited-use")
  end

  defp connect_google(conn, view) do
    {:error, {:redirect, %{to: url}}} = view |> element("#google-connect") |> render_click()

    get(conn, ~p"/auth/google/sending/callback", %{
      "code" => "code",
      "state" => authorise_params(url)["state"]
    })
  end

  defp stub_google(scope, send_reply \\ %{"id" => "message-1"}) do
    stub_provider(%{
      "/token" => %{
        "access_token" => "access",
        "refresh_token" => "refresh",
        "expires_in" => 3600,
        "scope" => scope,
        "id_token" =>
          id_token(%{"sub" => "account", "email" => "holly@gmail.com", "name" => "Holly"})
      },
      "/gmail/v1/users/me/messages/send" => send_reply
    })
  end

  defp choose(view, method),
    do: view |> element("#sending-method-#{method}") |> render_click()
end
