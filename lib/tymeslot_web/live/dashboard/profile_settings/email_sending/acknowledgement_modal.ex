defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.AcknowledgementModal do
  @moduledoc """
  Acknowledgement shown the first time an organiser switches custom sending on.

  Sending from their own address moves delivery to their email provider: a
  rejected message is not resent from the platform address, a successful test
  proves acceptance rather than inbox delivery, and the provider's sending
  limits apply. The organiser reads that once, ticks the box and continues;
  setup appears only afterwards.

  Stateless function component rendered by `EmailSendingComponent`, which
  owns the open state and records the acknowledgement. The checkbox posts
  `custom_sending_acknowledgement_change`, Continue submits
  `continue_custom_sending` and Cancel (or dismissing the modal) pushes
  `cancel_custom_sending_acknowledgement`, all to `@myself`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.LiveView.JS

  attr :understood, :boolean, required: true
  attr :myself, :any, required: true

  @spec acknowledgement_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def acknowledgement_modal(assigns) do
    ~H"""
    <.confirm_modal
      id="custom-sending-acknowledgement-modal"
      show={true}
      title={dgettext("dashboard_email_sending", "Send booking emails from your own address")}
      icon="hero-envelope"
      confirm_variant={:primary}
      confirm_label={dgettext("dashboard_email_sending", "Continue to setup")}
      confirm_form="custom-sending-acknowledgement-form"
      confirm_disabled={!@understood}
      on_cancel={JS.push("cancel_custom_sending_acknowledgement", target: @myself)}
      data-testid="custom-sending-acknowledgement-continue"
    >
      <p class="text-tymeslot-700">
        {dgettext(
          "dashboard_email_sending",
          "Your guests' confirmations, reminders and cancellations will be sent by your email provider instead of Tymeslot."
        )}
      </p>

      <ul class="space-y-2 list-disc pl-5 text-tymeslot-600">
        <li>
          {dgettext(
            "dashboard_email_sending",
            "If your provider rejects a message, it isn't sent. Tymeslot won't send it from its own address instead, and we'll email you if sending starts failing."
          )}
        </li>
        <li>
          {dgettext(
            "dashboard_email_sending",
            "A successful test means your provider accepted the message. Whether it reaches the inbox depends on your domain's SPF, DKIM and DMARC settings."
          )}
        </li>
        <li>
          {dgettext(
            "dashboard_email_sending",
            "Your provider's sending limits apply. Group events and polls can send many emails at once."
          )}
        </li>
      </ul>

      <:extra>
        <.info_box variant={:info} class="mb-0! p-4!">
          <p class="font-semibold">
            {dgettext("dashboard_email_sending", "Tip: use a dedicated sending login")}
          </p>
          <p class="mt-1">
            {dgettext(
              "dashboard_email_sending",
              "We recommend an address used only for sending, such as bookings@yourdomain.com, or an app password instead of your main password. Your credentials are encrypted and only ever used to send your booking emails. A separate login keeps your main mailbox apart, and you can revoke it at any time without affecting anything else."
            )}
          </p>
        </.info_box>

        <.form
          for={%{}}
          as={:acknowledgement}
          id="custom-sending-acknowledgement-form"
          phx-change="custom_sending_acknowledgement_change"
          phx-submit="continue_custom_sending"
          phx-target={@myself}
          novalidate
        >
          <label
            for="custom-sending-acknowledgement-understood"
            class="flex items-start gap-3 cursor-pointer text-tymeslot-800"
          >
            <.input
              type="checkbox"
              id="custom-sending-acknowledgement-understood"
              name="acknowledgement[understood]"
              value={@understood}
            />
            <span>
              {dgettext(
                "dashboard_email_sending",
                "I understand that my email provider will deliver these emails."
              )}
            </span>
          </label>
        </.form>
      </:extra>
    </.confirm_modal>
    """
  end
end
