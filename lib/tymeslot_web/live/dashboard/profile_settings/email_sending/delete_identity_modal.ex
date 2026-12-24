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
  alias Tymeslot.EmailSending.AccountProvider

  attr :method, :atom, required: true, doc: "the saved identity's method"
  attr :myself, :any, required: true

  @spec delete_identity_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def delete_identity_modal(assigns) do
    assigns = assign(assigns, :copy, copy(assigns.method))

    ~H"""
    <.confirm_modal
      id="smtp-delete-modal"
      show={true}
      title={@copy.title}
      icon="hero-trash"
      confirm_label={@copy.confirm}
      cancel_label={@copy.cancel}
      on_cancel={JS.push("cancel_delete_smtp", target: @myself)}
      on_confirm={JS.push("delete_smtp", target: @myself)}
      data-testid="smtp-delete-confirm"
    >
      <p>{@copy.body}</p>
    </.confirm_modal>
    """
  end

  defp copy(:smtp) do
    %{
      title: dgettext("dashboard_email_sending", "Delete this SMTP identity?"),
      confirm: dgettext("dashboard_email_sending", "Delete identity and credentials"),
      cancel: dgettext("dashboard_email_sending", "Keep identity"),
      body:
        dgettext(
          "dashboard_email_sending",
          "This removes the saved credentials. Scheduling emails will use the platform sender."
        )
    }
  end

  defp copy(method) do
    %{
      title:
        dgettext("dashboard_email_sending", "Disconnect this %{provider} account?",
          provider: AccountProvider.name(method)
        ),
      confirm: dgettext("dashboard_email_sending", "Disconnect account"),
      cancel: dgettext("dashboard_email_sending", "Keep it connected"),
      body:
        dgettext(
          "dashboard_email_sending",
          "Tymeslot deletes its access to the account, and scheduling emails will use the platform sender. Calendar and video connections are not affected."
        )
    }
  end
end
