defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingAdminSettingTest do
  @moduledoc """
  The instance admin setting `:custom_sender_enabled` decides whether the
  profile page offers email sending at all: off means invisible, and an event
  sent to a component mounted before the switch changes nothing.
  """

  # Mutates the global admin settings and Application env.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :emails
  @moduletag :live
  @moduletag sync: [:app_env, :global_state]

  import Tymeslot.AppSettingsEnvHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.AppSettings
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Repo

  @attrs %{
    "host" => "smtp.example.com",
    "username" => "smtp-owner-account",
    "password" => "smtp-password-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Appointments"
  }

  setup :restore_app_settings_env
  setup :setup_dashboard_user

  setup do
    AppSettings.load!()
    :ok
  end

  test "the profile page hides email sending when the setting is off", %{conn: conn, user: user} do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    identity = saved_smtp_settings(user, @attrs, enabled: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    assert has_element?(view, "#use-custom-smtp[aria-checked='true']")

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})

    # A component mounted before the switch ignores what it is sent: with the
    # setting on, this event would switch the identity off.
    view |> with_target("#email-sending-settings") |> render_click("toggle_custom_smtp", %{})
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled

    {:ok, view, html} = live(conn, ~p"/dashboard/settings")
    refute has_element?(view, "#email-sending-settings")
    refute html =~ "use-custom-smtp"
  end
end
