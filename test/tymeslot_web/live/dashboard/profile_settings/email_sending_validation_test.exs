defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingValidationTest do
  @moduledoc """
  Exercises SMTP form validation and the connection-security select.

  None of these paths opens an SMTP connection: invalid input is refused
  before testing, and the server derives the port from the chosen mode.
  Submitted credentials never return in HTML or retained LiveView state.
  """

  use TymeslotWeb.LiveCase, async: false

  @moduletag :emails
  @moduletag :live
  @moduletag :security
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.EmailSending
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages

  @attrs %{
    "host" => "smtp.example.com",
    "security" => "starttls",
    "username" => "smtp-owner-account",
    "password" => "smtp-password-secret",
    "from_address" => "bookings@brand.example.com",
    "from_name" => "Brand appointments"
  }

  setup :setup_custom_sender_dashboard_user

  setup do
    with_config(:tymeslot, custom_sender_enabled: true)
    :ok
  end

  test "validation reports invalid settings without reflecting submitted credentials", context do
    {:ok, view, initial_html} = open_smtp_settings(context.conn)
    initial_ids = credential_ids(initial_html)

    html =
      view
      |> with_target("#email-sending-settings")
      |> render_submit("test_and_save_smtp", %{
        "smtp" => Map.merge(@attrs, %{"host" => "127.0.0.1", "port" => "25"})
      })

    refute_secrets(html)
    assert Enum.all?(initial_ids, &(not has_element?(view, "##{&1}")))
    assert length(credential_ids(html)) == 2
    assert has_element?(view, "[aria-invalid='true']")
    assert has_element?(view, "#app-flash-group-error", ErrorMessages.message(:invalid_settings))
    refute has_element?(view, "#app-flash-group-info")
    assert {:error, :not_found} = EmailSending.get_settings(context.user)
  end

  test "public field validation keeps browser credential inputs stable without retaining secrets",
       context do
    {:ok, view, initial_html} = open_smtp_settings(context.conn)
    initial_ids = credential_ids(initial_html)
    assert length(initial_ids) == 2

    for field <- ~w(from_address from_name host security) do
      html =
        view
        |> with_target("#email-sending-settings")
        |> render_change("validate_smtp", %{
          "smtp" => @attrs,
          "_target" => ["smtp", field]
        })

      assert credential_ids(html) == initial_ids
      refute has_element?(view, "#app-flash-group-error")
      refute has_element?(view, "#app-flash-group-info")
      assert has_element?(view, "#smtp-from-address[value='#{@attrs["from_address"]}']")
      assert has_element?(view, "input[name='smtp[username]'][value='']")
      assert has_element?(view, "input[name='smtp[password]'][value='']")
      refute_secrets(html)
      retained_state = :erlang.term_to_binary(:sys.get_state(view.pid))
      refute retained_state =~ @attrs["username"]
      refute retained_state =~ @attrs["password"]
    end

    assert {:error, :not_found} = EmailSending.get_settings(context.user)
  end

  test "an invalid submission without a change event still blocks activation", context do
    saved_smtp_settings(context.user, @attrs)
    {:ok, view, _html} = open_smtp_settings(context.conn)

    view
    |> with_target("#email-sending-settings")
    |> render_submit("test_and_save_smtp", %{
      "smtp" => Map.put(@attrs, "host", "127.0.0.1")
    })

    assert offered_controls(view) ==
             ~w(use-custom-smtp smtp-security-trigger smtp-test-save smtp-delete)

    view |> with_target("#email-sending-settings") |> render_click("enable_smtp")
    {:ok, settings} = EmailSending.get_settings(context.user)
    refute settings.enabled
  end

  test "validation stays quiet when the feature is switched off mid-session", context do
    {:ok, view, _html} = open_smtp_settings(context.conn)
    with_config(:tymeslot, custom_sender_enabled: false)

    for field <- ~w(host from_name) do
      view
      |> with_target("#email-sending-settings")
      |> render_change("validate_smtp", %{"smtp" => @attrs, "_target" => ["smtp", field]})
    end

    refute has_element?(view, "#app-flash-group-error")
  end

  test "choosing implicit TLS sets port 465", context do
    {:ok, view, _html} = open_smtp_settings(context.conn)
    assert has_element?(view, "label[for='smtp-security']", "Connection security")
    assert has_element?(view, "#smtp-security-text", "Required STARTTLS (port 587)")
    assert has_element?(view, "#smtp-security-field[data-port='587']")

    assert has_element?(
             view,
             "#smtp-security option[value='implicit_tls']",
             "Implicit TLS (port 465)"
           )

    refute has_element?(view, "[name='smtp[port]']")

    view
    |> form("#user-smtp-form")
    |> render_change(%{
      "smtp" => %{"security" => "implicit_tls"},
      "_target" => ["smtp", "security"]
    })

    assert has_element?(view, "#smtp-security-text", "Implicit TLS (port 465)")
    # The port the server derived from the chosen mode, not the option's label.
    assert has_element?(view, "#smtp-security-field[data-port='465']")
    assert has_element?(view, "input[name='smtp[security]'][value='implicit_tls']")
    refute has_element?(view, "[name='smtp[port]']")
    assert {:error, :not_found} = EmailSending.get_settings(context.user)
  end

  test "an invalid mode is rejected and choosing a valid one clears security and port errors",
       context do
    {:ok, view, _html} = open_smtp_settings(context.conn)

    view
    |> with_target("#email-sending-settings")
    |> render_submit("test_and_save_smtp", %{
      "smtp" => Map.merge(@attrs, %{"security" => "none", "port" => "587"})
    })

    assert has_element?(
             view,
             "#smtp-security-trigger[aria-invalid='true'][aria-describedby='smtp-security-error']"
           )

    assert has_element?(view, "#smtp-security-error")
    assert {:error, :not_found} = EmailSending.get_settings(context.user)

    view
    |> form("#user-smtp-form")
    |> render_change(%{
      "smtp" => %{"security" => "implicit_tls"},
      "_target" => ["smtp", "security"]
    })

    refute has_element?(view, "#smtp-security-trigger[aria-invalid]")
    refute has_element?(view, "#smtp-security-error")
    assert has_element?(view, "input[name='smtp[security]'][value='implicit_tls']")
    assert {:error, :not_found} = EmailSending.get_settings(context.user)
  end

  defp refute_secrets(html) do
    refute html =~ @attrs["username"]
    refute html =~ @attrs["password"]
    refute html =~ "username_encrypted"
    refute html =~ "password_encrypted"
  end

  # Input identity controls whether LiveView preserves a browser-owned value
  # during validation or discards it at a submission/settings boundary.
  defp credential_ids(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("input[data-smtp-credential]")
    |> Floki.attribute("id")
  end
end
