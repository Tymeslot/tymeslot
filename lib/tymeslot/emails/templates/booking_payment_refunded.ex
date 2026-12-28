defmodule Tymeslot.Emails.Templates.BookingPaymentRefunded do
  @moduledoc """
  Attendee email confirming that a booking payment has been refunded — fully
  or partially. Built from a normalised `RefundContext` struct so raw Stripe
  payloads never reach the template layer.

  Sent by `Tymeslot.Workers.SendBookingPaymentRefunded` once a refund has
  gone through.
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.Stack

  alias Tymeslot.Emails.Shared.{
    Formatting,
    MjmlEmail,
    ReportLine,
    Sanitise,
    Styles,
    TemplateHelper,
    Text
  }

  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Locales

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  # A refund is a remedial event — use the cancelled intent palette so
  # the surface palette matches the user's mental model.
  @intent :cancelled

  defmodule RefundContext do
    @moduledoc """
    Normalised data passed to the refund email template.

    Building this struct in the worker keeps the template free of any
    knowledge of database schemas or Stripe payloads.

    `refunded_amount_cents` is what was refunded, without any share a lost
    dispute took back, and `is_full_refund?` compares that with the
    payment.
    """

    @enforce_keys [
      :attendee_email,
      :attendee_name,
      :host_name,
      :meeting_title,
      :amount_cents,
      :refunded_amount_cents,
      :currency,
      :is_full_refund?,
      :locale
    ]
    defstruct [
      :attendee_email,
      :attendee_name,
      :host_email,
      :host_name,
      :meeting_title,
      :amount_cents,
      :refunded_amount_cents,
      :currency,
      :is_full_refund?,
      :locale,
      # How the host addresses their guests (`Tymeslot.Profiles.GuestAddress`),
      # nil for each language's usual form.
      :address_form,
      :email_sender,
      # The booking's abuse report link (`ReportLine`), nil while reports are off.
      :abuse_report_url
    ]

    @type t :: %__MODULE__{
            attendee_email: String.t(),
            attendee_name: String.t() | nil,
            host_email: String.t() | nil,
            host_name: String.t() | nil,
            meeting_title: String.t() | nil,
            amount_cents: pos_integer(),
            refunded_amount_cents: pos_integer(),
            currency: String.t(),
            is_full_refund?: boolean(),
            locale: String.t(),
            address_form: Tymeslot.AddressForm.form() | nil,
            email_sender: Sender.t() | nil
          }
  end

  @doc "Renders an attendee refund notice with its owner's nonsecret sending identity."
  @spec render(RefundContext.t()) :: Swoosh.Email.t()
  def render(%RefundContext{} = context) do
    locale = context.locale || Locales.booking_default_locale()

    RecipientLocale.with_guest(locale, context.address_form, fn ->
      has_name? = is_binary(context.attendee_name) and context.attendee_name != ""
      host_name = context.host_name || dgettext("emails_booking_changes", "your host")

      refunded_amount =
        Formatting.format_currency(context.refunded_amount_cents, context.currency)

      original_amount = Formatting.format_currency(context.amount_cents, context.currency)

      intro_copy = html_intro(context, has_name?, refunded_amount, original_amount)

      mjml_content = """
      #{Text.centered_text(intro_copy, padding: "8px 0 16px 0")}

      #{refund_details_card(context, refunded_amount, original_amount)}

      #{Text.system_footer_note(dgettext("emails_booking_changes", "Refunds typically take 5–10 business days to appear on your original payment method, depending on your bank."))}
      #{Text.system_footer_note(dgettext("emails_booking_changes", "If you have any questions, please reply to this email and %{name} will be happy to help.", name: host_name))}
      """

      organizer_details =
        TemplateHelper.build_organizer_details(
          %{
            organizer_name: host_name,
            organizer_email: nil,
            organizer_title: nil,
            organizer_avatar_url: nil
          },
          intent: @intent,
          eyebrow: dgettext("emails_booking_changes", "Refunded"),
          stage_title:
            if(context.is_full_refund?,
              do: dgettext("emails_booking_changes", "Your payment was refunded."),
              else: dgettext("emails_booking_changes", "A partial refund was issued.")
            ),
          stage_subtitle: refund_subtitle(context, refunded_amount),
          report_url: context.abuse_report_url
        )

      html_body = TemplateHelper.compile_template(mjml_content, organizer_details)

      MjmlEmail.base_email(sender: context.email_sender)
      |> to(
        if has_name?,
          do: {context.attendee_name, context.attendee_email},
          else: context.attendee_email
      )
      |> MjmlEmail.put_reply_to(context.host_name, context.host_email)
      |> subject(subject_line(context, refunded_amount))
      |> html_body(html_body)
      |> text_body(text_body(context, refunded_amount, original_amount, has_name?, host_name))
      |> ReportLine.put_text(context.abuse_report_url)
    end)
  end

  defp subject_line(%RefundContext{is_full_refund?: true}, amount),
    do: dgettext("emails_booking_changes", "Refund Issued - %{amount}", amount: amount)

  defp subject_line(_context, amount),
    do: dgettext("emails_booking_changes", "Partial Refund Issued - %{amount}", amount: amount)

  defp html_intro(context, true = _has_name?, refunded_amount, original_amount) do
    if context.is_full_refund? do
      dgettext(
        "emails_booking_changes",
        "Hi %{name} - your payment of %{amount} has been refunded in full.",
        name: context.attendee_name,
        amount: refunded_amount
      )
    else
      dgettext(
        "emails_booking_changes",
        "Hi %{name} - %{amount} of your %{original} payment has been refunded.",
        name: context.attendee_name,
        amount: refunded_amount,
        original: original_amount
      )
    end
  end

  defp html_intro(context, false = _has_name?, refunded_amount, original_amount) do
    if context.is_full_refund? do
      dgettext(
        "emails_booking_changes",
        "Hi - your payment of %{amount} has been refunded in full.",
        amount: refunded_amount
      )
    else
      dgettext(
        "emails_booking_changes",
        "Hi - %{amount} of your %{original} payment has been refunded.",
        amount: refunded_amount,
        original: original_amount
      )
    end
  end

  defp refund_subtitle(%RefundContext{meeting_title: title}, refunded_amount)
       when is_binary(title) and title != "" do
    dgettext("emails_booking_changes", "%{amount} returned for “%{title}”",
      amount: refunded_amount,
      title: title
    )
  end

  defp refund_subtitle(_context, refunded_amount) do
    dgettext("emails_booking_changes", "%{amount} returned to your card", amount: refunded_amount)
  end

  defp refund_details_card(context, refunded_amount, original_amount) do
    label = Sanitise.sanitize_for_email(dgettext("emails_booking_changes", "Refund details"))

    refund_line =
      Sanitise.sanitize_for_email(
        dgettext("emails_booking_changes", "Refunded amount: %{amount}", amount: refunded_amount)
      )

    original_line =
      Sanitise.sanitize_for_email(
        dgettext("emails_booking_changes", "Original payment: %{amount}", amount: original_amount)
      )

    meeting_line =
      if context.meeting_title do
        Sanitise.sanitize_for_email(
          dgettext("emails_booking_changes", "Meeting: %{title}", title: context.meeting_title)
        )
      end

    body_lines =
      [refund_line, original_line, meeting_line]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("<br/>\n")

    """
    #{Text.section_title(label)}
    #{Stack.spaced("""
      <mj-section
        background-color="#{Styles.canvas_soft()}"
        border-radius="#{Styles.card_radius()}"
        padding="20px 26px"
        css-class="mobile-card email-canvas-soft"
      >
        <mj-column>
          <mj-text
            font-size="15px"
            color="#{Styles.text_color(:primary)}"
            line-height="1.7"
            align="center"
          >
            #{body_lines}
          </mj-text>
        </mj-column>
      </mj-section>
    """)}
    """
  end

  defp text_body(context, refunded_amount, original_amount, has_name?, host_name) do
    intro = text_intro(context, has_name?, refunded_amount, original_amount)

    title_line =
      if context.meeting_title,
        do: dgettext("emails_booking_changes", "Meeting: %{title}", title: context.meeting_title)

    [
      dgettext("emails_booking_changes", "REFUND ISSUED"),
      "",
      intro,
      "",
      dgettext("emails_booking_changes", "REFUND DETAILS:"),
      dgettext("emails_booking_changes", "Refunded amount: %{amount}", amount: refunded_amount),
      dgettext("emails_booking_changes", "Original payment: %{amount}", amount: original_amount),
      title_line,
      "",
      dgettext(
        "emails_booking_changes",
        "Refunds typically take 5–10 business days to appear on your original payment method, depending on your bank."
      ),
      "",
      dgettext(
        "emails_booking_changes",
        "If you have any questions, please reply to this email and %{name} will be happy to help.",
        name: host_name
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp text_intro(context, true = _has_name?, refunded_amount, original_amount) do
    if context.is_full_refund? do
      dgettext(
        "emails_booking_changes",
        "Hi %{name}, your payment of %{amount} has been refunded in full.",
        name: context.attendee_name,
        amount: refunded_amount
      )
    else
      dgettext(
        "emails_booking_changes",
        "Hi %{name}, %{amount} of your %{original} payment has been refunded.",
        name: context.attendee_name,
        amount: refunded_amount,
        original: original_amount
      )
    end
  end

  defp text_intro(context, false = _has_name?, refunded_amount, original_amount) do
    if context.is_full_refund? do
      dgettext(
        "emails_booking_changes",
        "Hi, your payment of %{amount} has been refunded in full.",
        amount: refunded_amount
      )
    else
      dgettext(
        "emails_booking_changes",
        "Hi, %{amount} of your %{original} payment has been refunded.",
        amount: refunded_amount,
        original: original_amount
      )
    end
  end
end
