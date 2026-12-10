defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingDeleteTest do
  @moduledoc """
  Exercises deleting a saved sending identity through its confirmation modal.

  Deletion is guarded by the modal and by the identity's version, so neither a
  forged event nor a tab holding an older identity can remove current settings.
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

  @delete_confirm "#smtp-delete-modal [data-testid='smtp-delete-confirm']"

  setup :setup_custom_sender_dashboard_user

  setup do
    with_config(:tymeslot, custom_sender_enabled: true)
    :ok
  end

  test "deleting asks for confirmation in a modal", context do
    saved(context.user)
    {:ok, view, _html} = open_smtp_settings(context.conn)

    # A forged confirmation without the modal open deletes nothing.
    view |> with_target("#email-sending-settings") |> render_click("delete_smtp")
    assert {:ok, _still_saved} = EmailSending.get_settings(context.user)

    refute has_element?(view, "#smtp-delete-modal")
    view |> element("#smtp-delete") |> render_click()
    assert has_element?(view, "#smtp-delete-modal", "Delete this SMTP identity?")

    view |> element(@delete_confirm) |> render_click()
    assert {:error, :not_found} = EmailSending.get_settings(context.user)
    refute has_element?(view, "#smtp-delete-modal")
    assert_push_event(view, "focus", %{id: "use-custom-smtp"})
    assert_state(view, "platform")
    assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
    refute has_element?(view, "#user-smtp-form")

    assert has_element?(
             view,
             "#app-flash-group-info",
             "The saved SMTP identity and credentials were deleted."
           )

    refute has_element?(view, "#smtp-notice")
  end

  test "cancelling the delete modal keeps the identity", context do
    saved(context.user)
    {:ok, view, _html} = open_smtp_settings(context.conn)
    view |> element("#smtp-delete") |> render_click()

    view |> element("#smtp-delete-modal button", "Keep identity") |> render_click()
    refute has_element?(view, "#smtp-delete-modal")
    assert {:ok, _still_saved} = EmailSending.get_settings(context.user)
    assert has_element?(view, "#user-smtp-form")
    refute has_element?(view, "#app-flash-group-info")

    # Cancelling closes the modal for good: a later confirmation is refused.
    view |> with_target("#email-sending-settings") |> render_click("delete_smtp")
    assert {:ok, _still_saved} = EmailSending.get_settings(context.user)
  end

  test "a stale deletion cannot remove settings recreated by another tab", context do
    original = saved(context.user)
    {:ok, view, _html} = open_smtp_settings(context.conn)
    view |> element("#smtp-delete") |> render_click()
    :ok = EmailSending.delete_settings(context.user, {original.id, original.revision})
    replacement = saved(context.user, from_name: "Recreated identity")

    view |> element(@delete_confirm) |> render_click()
    assert has_element?(view, "#app-flash-group-error", ErrorMessages.message(:stale))
    {:ok, current} = EmailSending.get_settings(context.user)
    assert current.id == replacement.id
    assert current.from_name == "Recreated identity"
  end

  defp saved(user, overrides \\ []), do: saved_smtp_settings(user, @attrs, overrides)

  defp assert_state(view, state),
    do: assert(has_element?(view, "#smtp-status[data-state='#{state}']"))
end
