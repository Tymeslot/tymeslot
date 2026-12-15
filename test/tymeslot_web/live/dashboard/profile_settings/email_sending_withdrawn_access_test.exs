defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingWithdrawnAccessTest do
  @moduledoc """
  An owner who may no longer send from their own server, because their plan
  does not include it or the instance stopped offering it, keeps their saved
  identity. The profile page then shows only that identity, with the two
  actions still open to them: switching it off and deleting it. Everything
  that leads towards sending stays refused, forged events included.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :emails
  @moduletag :live
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Repo
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages

  defmodule DenyingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  @attrs %{
    "host" => "smtp.example.com",
    "security" => "starttls",
    "username" => "smtp-owner-account",
    "password" => "smtp-password-secret",
    "from_address" => "bookings@brand.example.com",
    "from_name" => "Brand appointments"
  }

  @delete_confirm "#smtp-delete-modal [data-testid='smtp-delete-confirm']"

  setup :setup_custom_sender_dashboard_user

  setup do
    with_scoped_config(:tymeslot,
      custom_sender_enabled: true,
      feature_access_checker: DenyingChecker
    )

    :ok
  end

  test "a saved identity is shown with only switch-off and delete", %{conn: conn, user: user} do
    saved(user, enabled: true)
    {:ok, view, html} = live(conn, ~p"/dashboard/settings")

    assert has_element?(view, "#smtp-withdrawn[data-state='enabled']", "on your account")
    assert has_element?(view, "#smtp-withdrawn", "bookings@brand.example.com")
    assert has_element?(view, "#smtp-switch-off")
    assert has_element?(view, "#smtp-delete")
    refute has_element?(view, "#user-smtp-form")
    refute html =~ "use-custom-smtp"
  end

  test "the owner can delete it through the confirmation", %{conn: conn, user: user} do
    saved(user, enabled: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

    view |> element("#smtp-delete") |> render_click()
    assert has_element?(view, "#smtp-delete-modal", "Delete this SMTP identity?")

    view |> element(@delete_confirm) |> render_click()

    assert {:error, :not_found} = EmailSending.get_settings(user)
    refute has_element?(view, "#smtp-withdrawn")
    refute has_element?(view, "#smtp-delete-modal")

    assert has_element?(
             view,
             "#app-flash-group-info",
             "The saved SMTP identity and credentials were deleted."
           )

    # Nothing is left to show once the identity is gone.
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    refute has_element?(view, "#email-sending-settings")
  end

  test "the owner can switch an enabled identity off", %{conn: conn, user: user} do
    identity = saved(user, enabled: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

    view |> element("#smtp-switch-off") |> render_click()

    refute Repo.get!(SendingIdentitySchema, identity.id).enabled
    assert has_element?(view, "#smtp-withdrawn[data-state='disabled']")
    refute has_element?(view, "#smtp-switch-off")
    assert has_element?(view, "#smtp-delete")
    assert has_element?(view, "#app-flash-group-info", "stays off")
  end

  test "forged events cannot open setup, test or acknowledge", %{conn: conn, user: user} do
    identity = saved(user, enabled: false)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    component = with_target(view, "#email-sending-settings")

    render_click(component, "toggle_custom_smtp", %{})
    refute has_element?(view, "#user-smtp-form")
    refute has_element?(view, "#custom-sending-acknowledgement-modal")
    assert has_element?(view, "#app-flash-group-error", ErrorMessages.message(:feature_disabled))

    render_submit(component, "test_and_save_smtp", %{"smtp" => @attrs})
    render_click(component, "custom_sending_acknowledgement_change", %{})
    render_click(component, "continue_custom_sending", %{})
    render_async(view, 5_000)

    current = Repo.get!(SendingIdentitySchema, identity.id)
    assert current.revision == identity.revision
    refute current.enabled
    refute has_element?(view, "#user-smtp-form")
    assert has_element?(view, "#smtp-withdrawn")
  end

  test "without a saved identity nothing is shown", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/dashboard/settings")

    refute has_element?(view, "#email-sending-settings")
    refute html =~ "use-custom-smtp"
  end

  test "an instance that stopped offering it is named as the reason", %{conn: conn, user: user} do
    with_scoped_config(:tymeslot, custom_sender_enabled: false)
    saved(user)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

    assert has_element?(view, "#smtp-withdrawn[data-state='disabled']", "on this instance")
    refute has_element?(view, "#smtp-switch-off")
  end

  defp saved(user, overrides \\ []), do: saved_smtp_settings(user, @attrs, overrides)
end
