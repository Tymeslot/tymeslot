defmodule Tymeslot.Emails.Templates.SettlingPaymentsCutOff do
  @moduledoc """
  Host-facing email sent when Tymeslot lost its access to their Stripe
  account with payments of cancelled bookings still in flight
  (`Tymeslot.Workers.SendSettlingPaymentsCutOff`), in the host's own
  language. It lists the payments, which the host alone can refund now.

  Built from a normalised `CutOffContext` struct, as the failed refund
  alert is (`Tymeslot.Emails.Templates.RefundFailed`).
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Cards,
    Formatting,
    Greeting,
    MjmlEmail,
    Sanitise,
    TemplateHelper,
    Text
  }

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  @intent :cancelled
  @dashboard_url "https://dashboard.stripe.com/"

  defmodule CutOffContext do
    @moduledoc """
    Normalised data for the email. `host_user_id` picks the language it is
    written in.
    """

    @enforce_keys [:host_email, :payments]
    defstruct [:host_email, :host_name, :host_user_id, :payments]

    @type payment :: %{
            amount_cents: pos_integer(),
            currency: String.t(),
            attendee_name: String.t() | nil,
            attendee_email: String.t() | nil,
            meeting_type_name: String.t() | nil
          }

    @type t :: %__MODULE__{
            host_email: String.t(),
            host_name: String.t() | nil,
            host_user_id: integer() | nil,
            payments: [payment(), ...]
          }
  end

  @doc """
  The email, in the language of the host identified by `host_user_id` (the
  default locale when there is none).
  """
  @spec render(CutOffContext.t()) :: Swoosh.Email.t()
  def render(%CutOffContext{} = context) do
    RecipientLocale.with_user_id_locale(context.host_user_id, fn ->
      host = %{name: context.host_name}
      facts = Enum.map(context.payments, &fact/1)

      MjmlEmail.base_email()
      |> to(recipient(context.host_name, context.host_email))
      |> subject(subject_line(length(facts)))
      |> html_body(html(host, facts))
      |> text_body(text(host, facts))
    end)
  end

  defp html(host, facts) do
    mjml_content = """
    #{Text.centered_html(Greeting.html(host), padding: "8px 0 4px 0", font_size: "16px")}

    #{Text.centered_text(intro(), padding: "0 0 16px 0")}

    #{Cards.details_card(Sanitise.sanitize_for_email(dgettext("emails_payments", "Payments to check")), Cards.facts_html(facts))}

    #{Text.section_title(dgettext("emails_payments", "What to do"))}
    #{Text.centered_text(next_steps(), padding: "0 0 14px 0")}
    #{Buttons.action_button(@intent, dgettext("emails_payments", "Open Stripe dashboard"), @dashboard_url, full_width: true)}
    """

    # A platform-to-host operational alert, as the failed refund one is.
    TemplateHelper.compile_system_template(
      mjml_content,
      dgettext("emails_payments", "Payments to check in Stripe"),
      subject_line(length(facts)),
      intent: @intent,
      eyebrow: dgettext("emails_payments", "Action required"),
      stage_title: dgettext("emails_payments", "Payments to check in Stripe"),
      stage_subtitle:
        dgettext("emails_payments", "Tymeslot no longer has access to your Stripe account")
    )
  end

  defp text(host, facts) do
    Enum.join(
      [
        dgettext("emails_payments", "PAYMENTS TO CHECK IN STRIPE"),
        "",
        Greeting.text(host),
        "",
        intro(),
        "",
        Enum.map_join(facts, "\n", fn {label, value} -> "#{label} #{value}" end),
        "",
        dgettext("emails_payments", "WHAT TO DO:"),
        next_steps(),
        @dashboard_url
      ],
      "\n"
    )
  end

  defp recipient(name, email) when is_binary(name) and name != "", do: {name, email}
  defp recipient(_name, email), do: email

  defp subject_line(count),
    do:
      dngettext(
        "emails_payments",
        "%{count} payment was still in progress when Tymeslot lost access to your Stripe account",
        "%{count} payments were still in progress when Tymeslot lost access to your Stripe account",
        count
      )

  defp intro,
    do:
      dgettext(
        "emails_payments",
        "The bookings below have been cancelled, but their payments were still in progress when Tymeslot lost access to your Stripe account: the money had not arrived yet, as a bank debit can take days, or its refund had not been made."
      )

  defp next_steps,
    do:
      dgettext(
        "emails_payments",
        "Tymeslot can no longer refund these payments for you. Check each one in your Stripe dashboard over the next two weeks, and refund the attendee there if the money arrives."
      )

  # One payment as label and value: who paid, then how much and what for.
  defp fact(payment) do
    label =
      case payment.attendee_name || payment.attendee_email do
        nil -> dgettext("emails_payments", "Attendee:")
        attendee -> "#{attendee}:"
      end

    details =
      Enum.reject(
        [
          Formatting.format_currency(payment.amount_cents, payment.currency),
          payment.meeting_type_name,
          payment.attendee_name && payment.attendee_email
        ],
        &(&1 in [nil, ""])
      )

    {label, Enum.join(details, ", ")}
  end
end
