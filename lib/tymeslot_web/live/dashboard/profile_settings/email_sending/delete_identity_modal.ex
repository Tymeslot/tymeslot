defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.DeleteIdentityModal do
  @moduledoc """
  Confirmation shown before an organiser deletes their saved sending identity.

  Stateless function component rendered by `EmailSendingComponent`, which owns
  the open state and performs the deletion. Confirm pushes `delete_smtp` and
  Cancel (or dismissing the modal) pushes `cancel_delete_smtp`, both to
  `@myself`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.LiveView.JS

  attr :myself, :any, required: true

  @spec delete_identity_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def delete_identity_modal(assigns) do
    ~H"""
    <.confirm_modal
      id="smtp-delete-modal"
      show={true}
      title={dgettext("dashboard_email_sending", "Delete this SMTP identity?")}
      icon="hero-trash"
      confirm_label={dgettext("dashboard_email_sending", "Delete identity and credentials")}
      cancel_label={dgettext("dashboard_email_sending", "Keep identity")}
      on_cancel={JS.push("cancel_delete_smtp", target: @myself)}
      on_confirm={JS.push("delete_smtp", target: @myself)}
      data-testid="smtp-delete-confirm"
    >
      <p>
        {dgettext(
          "dashboard_email_sending",
          "This removes the saved credentials. Scheduling emails will use the platform sender."
        )}
      </p>
    </.confirm_modal>
    """
  end
end
