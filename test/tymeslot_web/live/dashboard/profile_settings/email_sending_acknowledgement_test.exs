defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingAcknowledgementTest do
  @moduledoc "Exercises the acknowledgement an organiser gives before custom sending setup."

  use TymeslotWeb.LiveCase, async: false

  @moduletag :emails
  @moduletag :live
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Auth
  alias Tymeslot.EmailSending
  alias Tymeslot.Repo

  @modal "#custom-sending-acknowledgement-modal"
  @continue "#{@modal} [data-testid='custom-sending-acknowledgement-continue']"
  @form "#custom-sending-acknowledgement-form"

  setup :setup_dashboard_user

  setup do
    with_config(:tymeslot, custom_sender_enabled: true)
    :ok
  end

  defp switch_on(conn) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    view |> element("#use-custom-smtp") |> render_click()
    view
  end

  defp tick(view, understood) do
    view |> form(@form, acknowledgement: %{understood: understood}) |> render_change()
  end

  test "switching on for the first time opens the acknowledgement", %{conn: conn} do
    view = switch_on(conn)

    assert has_element?(view, @modal, "Send booking emails from your own address")
    assert has_element?(view, @modal, "Tip: use a dedicated sending login")
    refute has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
  end

  test "continue stays disabled until the box is ticked", %{conn: conn} do
    view = switch_on(conn)
    assert has_element?(view, "#{@continue}[disabled]")

    tick(view, "true")
    refute has_element?(view, "#{@continue}[disabled]")
    assert has_element?(view, @continue)

    tick(view, "false")
    assert has_element?(view, "#{@continue}[disabled]")
  end

  test "continuing reveals setup and records the acknowledgement", %{conn: conn, user: user} do
    view = switch_on(conn)
    tick(view, "true")
    view |> form(@form, acknowledgement: %{understood: "true"}) |> render_submit()

    refute has_element?(view, @modal)
    assert has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#use-custom-smtp[aria-checked='true']")
    assert has_element?(view, "#smtp-account-emails-note", "Account and security emails")

    assert {:ok, %{custom_sender_acknowledged_at: %DateTime{}}} = Auth.get_user(user.id)
  end

  test "a forged continue without the box ticked records nothing", %{conn: conn, user: user} do
    view = switch_on(conn)
    view |> form(@form, acknowledgement: %{understood: "false"}) |> render_submit()

    assert has_element?(view, @modal)
    refute has_element?(view, "#user-smtp-form")
    refute EmailSending.acknowledged?(user)
  end

  test "cancel leaves custom sending off", %{conn: conn, user: user} do
    view = switch_on(conn)
    tick(view, "true")
    view |> element("#{@modal} button", "Cancel") |> render_click()

    refute has_element?(view, @modal)
    refute has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
    refute EmailSending.acknowledged?(user)
  end

  test "dismissing the modal leaves custom sending off", %{conn: conn} do
    view = switch_on(conn)
    view |> element("#{@modal} button[aria-label='Close modal']") |> render_click()

    refute has_element?(view, @modal)
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
  end

  test "an acknowledged user goes straight to setup", %{conn: conn} do
    view = switch_on(conn)
    tick(view, "true")
    view |> form(@form, acknowledgement: %{understood: "true"}) |> render_submit()

    view = switch_on(conn)

    refute has_element?(view, @modal)
    assert has_element?(view, "#user-smtp-form")
  end

  # Acknowledges, withdraws the acknowledgement as another session could, and
  # submits a test with setup open, leaving the modal reopened over setup.
  defp refused_test(conn, user) do
    view = switch_on(conn)
    tick(view, "true")
    view |> form(@form, acknowledgement: %{understood: "true"}) |> render_submit()

    {:ok, acknowledged} = Auth.get_user(user.id)
    acknowledged |> Changeset.change(custom_sender_acknowledged_at: nil) |> Repo.update!()

    view
    |> form("#user-smtp-form",
      smtp: %{
        host: "smtp.example.com",
        security: "starttls",
        username: "ack-fixture-account",
        password: "ack-fixture-secret",
        from_address: "bookings@example.com",
        from_name: "Appointments"
      }
    )
    |> render_submit()

    render_async(view, 5_000)
    view
  end

  test "a test refused for a missing acknowledgement asks for it again", %{
    conn: conn,
    user: user
  } do
    view = refused_test(conn, user)

    assert has_element?(view, @modal)
    assert has_element?(view, "#smtp-error", "Confirm how custom sending works")
    assert {:error, :not_found} = EmailSending.get_settings(user)
  end

  test "cancelling after a refused test switches custom sending off", %{conn: conn, user: user} do
    view = refused_test(conn, user)
    assert has_element?(view, "#user-smtp-form")

    view |> element("#{@modal} button", "Cancel") |> render_click()

    refute has_element?(view, @modal)
    refute has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
    refute EmailSending.acknowledged?(user)
  end

  test "a continue sent while the modal is closed records nothing", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    component = with_target(view, "#email-sending-settings")
    understood = %{"acknowledgement" => %{"understood" => "true"}}

    render_hook(component, "custom_sending_acknowledgement_change", understood)
    render_hook(component, "continue_custom_sending", understood)

    refute EmailSending.acknowledged?(user)
    refute has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
  end
end
