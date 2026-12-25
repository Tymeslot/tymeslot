defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingMicrosoftTest do
  @moduledoc """
  An organiser sends booking emails from their Microsoft account: choosing the
  method in the settings, going to Microsoft and back, and what the page says
  while the account works, fails or is no longer offered.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :emails

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [authorise_params: 1, stub_provider: 1]

  alias Phoenix.Flash
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Repo

  @smtp %{
    "host" => "smtp.example.com",
    "username" => "smtp-login",
    "password" => "smtp-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }

  @fresh_tokens %{
    "access_token" => "fresh-access-token",
    "refresh_token" => "rotated-refresh-token",
    "expires_in" => 3600
  }

  setup :offer_microsoft_sending
  setup :setup_custom_sender_dashboard_user

  test "connects an account from the settings page and returns to it sending",
       %{conn: conn, user: user} do
    stub_provider(%{
      "/common/oauth2/v2.0/token" => %{
        "access_token" => "access",
        "refresh_token" => "refresh",
        "expires_in" => 3600,
        "scope" => "Mail.Send User.Read"
      },
      "/v1.0/me" => %{"id" => "account", "mail" => "holly@example.com", "displayName" => "Holly"},
      "/v1.0/me/sendMail" => &Conn.send_resp(&1, 202, "")
    })

    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "microsoft")
    refute has_element?(view, "#user-smtp-form")

    assert {:error, {:redirect, %{to: url}}} =
             view |> element("#microsoft-connect") |> render_click()

    conn =
      get(conn, ~p"/auth/outlook/sending/callback", %{
        "code" => "code",
        "state" => authorise_params(url)["state"]
      })

    assert redirected_to(conn) == "/dashboard/settings#email-sending-settings"
    assert Flash.get(conn.assigns.flash, :info) =~ "now sent from holly@example.com"

    {:ok, view, _html} = conn |> recycle() |> live(~p"/dashboard/settings")
    assert has_element?(view, "#smtp-status[data-state='enabled']")
    assert has_element?(view, "#smtp-delivery-status", "holly@example.com")
    assert has_element?(view, "#microsoft-connect", "Connect again")

    assert {:ok, %Sender{method: :microsoft}} =
             EmailSending.resolve_booking_sender(%{organizer_user_id: user.id})
  end

  test "a refusal at the callback says what to do and saves nothing", %{conn: conn, user: user} do
    stub_provider(%{
      "/common/oauth2/v2.0/token" => %{
        "access_token" => "access",
        "refresh_token" => "refresh",
        "expires_in" => 3600,
        "scope" => "User.Read"
      }
    })

    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "microsoft")
    {:error, {:redirect, %{to: url}}} = view |> element("#microsoft-connect") |> render_click()

    conn =
      get(conn, ~p"/auth/outlook/sending/callback", %{
        "code" => "code",
        "state" => authorise_params(url)["state"]
      })

    assert Flash.get(conn.assigns.flash, :error) =~ "did not grant permission to send email"
    assert Repo.get_by(SendingIdentitySchema, user_id: user.id) == nil
  end

  test "an instance that does not offer Microsoft shows no choice", %{conn: conn} do
    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)
    {:ok, view, _html} = open_smtp_settings(conn)

    refute has_element?(view, "#sending-method")
    assert has_element?(view, "#user-smtp-form")

    # A forged event cannot choose what is not offered.
    view
    |> with_target("#email-sending-settings")
    |> render_click("choose_sending_method", %{"method" => "microsoft"})

    refute has_element?(view, "#microsoft-connect")
  end

  test "a page open while the method is switched off falls back to SMTP", %{conn: conn} do
    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "microsoft")
    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)

    html = view |> element("#microsoft-connect") |> render_click()

    assert html =~ "no longer available on this instance"
    assert has_element?(view, "#user-smtp-form")
    refute has_element?(view, "#sending-method")
  end

  test "switching between methods changes nothing that is saved", %{conn: conn, user: user} do
    saved_smtp_settings(user, @smtp, enabled: true)
    {:ok, view, _html} = open_smtp_settings(conn)

    choose(view, "microsoft")
    assert has_element?(view, "#microsoft-sending", "replaces your saved SMTP identity")
    assert has_element?(view, "#smtp-status[data-state='enabled']")

    choose(view, "smtp")
    assert has_element?(view, "#smtp-host[value='smtp.example.com']")
  end

  test "the SMTP form over a connected account starts empty and asks for credentials",
       %{conn: conn, user: user} do
    saved_microsoft_identity(user)
    {:ok, view, _html} = open_smtp_settings(conn)
    choose(view, "smtp")

    assert has_element?(view, "#smtp-from-address[value='']")
    assert has_element?(view, "input[name='smtp[password]'][required]")
    assert render(view) =~ "Saving SMTP settings replaces your connected Microsoft account."
  end

  test "an account to reconnect says so, and offers it", %{conn: conn, user: user} do
    saved_microsoft_identity(user,
      last_error: "reconnect_required",
      last_failed_at: DateTime.utc_now()
    )

    {:ok, view, _html} = open_smtp_settings(conn)

    assert has_element?(view, "#smtp-status[data-state='attention']")
    assert has_element?(view, "#smtp-delivery-error", "Connect it again to resume sending")
    assert has_element?(view, "#microsoft-connect", "Connect again")
  end

  test "a connected account the instance stopped offering says who sends now",
       %{conn: conn, user: user} do
    saved_microsoft_identity(user)
    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)
    {:ok, view, _html} = open_smtp_settings(conn)

    assert has_element?(view, "#smtp-status[data-state='unavailable']")
    assert render(view) =~ "This instance no longer offers sending through Microsoft."
  end

  describe "switching a connected account off and on again" do
    test "needs no new connection", %{conn: conn, user: user} do
      test_pid = self()

      # Holds the token request, so that the page can be seen waiting for it.
      stub_provider(%{
        "/common/oauth2/v2.0/token" => fn conn ->
          send(test_pid, {:refreshing, self()})

          receive do
            :answer -> ReqTest.json(conn, @fresh_tokens)
          end
        end
      })

      saved_microsoft_identity(user, token_expires_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      toggle(view)
      assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
      refute identity(user).enabled

      toggle(view)
      assert_receive {:refreshing, request}, 5_000
      assert has_element?(view, "#smtp-status[data-state='switching-on']")
      assert has_element?(view, "#microsoft-connect[disabled]")
      send(request, :answer)

      assert render_async(view, 5_000) =~ "Scheduling emails use your Microsoft account."
      assert has_element?(view, "#use-custom-smtp[aria-checked='true']")
      assert has_element?(view, "#smtp-status[data-state='enabled']")
      assert identity(user).enabled

      assert {:ok, %Sender{method: :microsoft}} =
               EmailSending.resolve_booking_sender(%{organizer_user_id: user.id})
    end

    test "offers to connect again when Microsoft ended its access", %{conn: conn, user: user} do
      stub_provider(%{"/common/oauth2/v2.0/token" => &refuse(&1, 400, "invalid_grant")})
      saved_microsoft_identity(user, enabled: false, token_expires_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      toggle(view)
      render_async(view, 5_000)

      assert has_element?(view, "#smtp-error", "Connect it again to resume sending")
      assert has_element?(view, "#microsoft-connect:not([disabled])", "Connect again")
      refute identity(user).enabled
    end

    # Found by the keep-alive sweep while it was off, which writes to nobody.
    test "one already known to have lost its access says so only when switched on",
         %{conn: conn, user: user} do
      stub_provider(%{"/common/oauth2/v2.0/token" => &refuse(&1, 400, "invalid_grant")})

      saved_microsoft_identity(user,
        enabled: false,
        token_expires_at: DateTime.utc_now(),
        last_error: "reconnect_required",
        last_failed_at: DateTime.utc_now()
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
      assert has_element?(view, "#smtp-status[data-state='disabled']")
      refute has_element?(view, "#smtp-delivery-error")
      refute has_element?(view, "#smtp-error")

      toggle(view)
      render_async(view, 5_000)

      assert has_element?(view, "#smtp-error", "Connect it again to resume sending")
      assert has_element?(view, "#microsoft-connect:not([disabled])", "Connect again")
      refute identity(user).enabled
    end

    test "says whose the fault is when Microsoft refuses the app", %{conn: conn, user: user} do
      stub_provider(%{"/common/oauth2/v2.0/token" => &refuse(&1, 401, "invalid_client")})

      saved_microsoft_identity(user, enabled: false, token_expires_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      toggle(view)
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#smtp-error",
               "refusing this Tymeslot instance, not your account"
             )

      refute identity(user).enabled
    end

    test "goes back to off while Microsoft cannot be reached", %{conn: conn, user: user} do
      stub_provider(%{
        "/common/oauth2/v2.0/token" => &refuse(&1, 503, "temporarily_unavailable")
      })

      saved_microsoft_identity(user, enabled: false, token_expires_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      toggle(view)
      render_async(view, 5_000)

      assert has_element?(view, "#smtp-error", "Microsoft is not responding at the moment")
      assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
      assert has_element?(view, "#smtp-status", "currently use the platform sender")
      refute identity(user).enabled
    end

    test "opens setup for an account without its tokens", %{conn: conn, user: user} do
      saved_microsoft_identity(user)
      {:ok, _counts} = EmailSending.purge_all_credentials()

      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
      toggle(view)

      assert has_element?(view, "#smtp-status[data-state='disabled']")
      assert has_element?(view, "#microsoft-connect:not([disabled])", "Connect again")
    end
  end

  test "disconnecting deletes the account and its tokens", %{conn: conn, user: user} do
    saved_microsoft_identity(user)
    {:ok, view, _html} = open_smtp_settings(conn)

    view |> element("#smtp-delete", "Disconnect Microsoft account") |> render_click()
    assert has_element?(view, "#smtp-delete-modal", "Disconnect this Microsoft account?")
    view |> element("[data-testid='smtp-delete-confirm']") |> render_click()

    assert render(view) =~ "Your Microsoft account was disconnected"
    assert Repo.get_by(SendingIdentitySchema, user_id: user.id) == nil
  end

  defp toggle(view), do: view |> element("#use-custom-smtp") |> render_click()

  defp identity(user), do: Repo.get_by!(SendingIdentitySchema, user_id: user.id)

  defp refuse(conn, status, code),
    do: conn |> Conn.put_status(status) |> ReqTest.json(%{"error" => code})

  defp choose(view, method),
    do: view |> element("#sending-method-#{method}") |> render_click()
end
