defmodule Tymeslot.Workers.SendBookingPaymentRefunded do
  @moduledoc """
  Sends the attendee email confirming a booking-payment refund.

  Enqueued by `Tymeslot.MeetingPayments.Refunds.Settlement` in the
  transaction that settles a recorded refund (full or partial) as
  succeeded, whatever decided it and whoever settles it (a refund attempt,
  or `charge.refunded` reconciling a pending refund), so one refund sends
  one email. A refund made outside Tymeslot (in the Stripe dashboard), which
  `charge.refunded` records as external, sends no email.

  Loads a fresh booking-payment row inside `perform/1` so the email reflects
  the row's committed state, not whatever was in flight when the job was
  enqueued. The retained host user ID selects the same tested sending identity
  as booking notifications, even after the meeting itself is deleted. Deleted
  hosts are discarded without deriving ownership from retained email addresses.
  Standard bounded retry and circuit-breaker handling apply on the `:emails`
  queue.

  The email names the refunds made at Stripe
  (`MeetingPayments.refunds_made_cents/1`), never what a lost dispute
  took back: the attendee's bank has told them about the chargeback, and
  a payment that only a dispute repaid sends nothing.

  One waiting job covers a payment however long it waits, which can be a day
  and a half for a host's own email account: the email names the refunded total
  as it stands when it is sent, so a refund settled meanwhile is in it. A job
  already running covers nothing more, since it may have read the total before
  the refund settled, so a refund settled then gets a job of its own. The total
  that job sends is the latest, so an older one that has yet to send its own
  leaves it to the newer.

  The send is claimed through `Tymeslot.Jobs.DeliveryClaims`, so a job the
  Oban lifeline rescues after the email went out does not send it again.
  """

  use Oban.Worker,
    queue: :emails,
    max_attempts: 5,
    priority: 1,
    unique: [
      keys: [:booking_payment_id],
      states: [:available, :scheduled, :retryable, :suspended],
      period: :infinity
    ]

  # Names the refunded booking in the booker's own language.
  use TymeslotWeb.Gettext.Audience, :guest

  require Logger

  alias Tymeslot.Auth
  alias Tymeslot.Emails.BookingDelivery
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.ReportLine
  alias Tymeslot.Emails.Templates.BookingPaymentRefunded
  alias Tymeslot.Emails.Templates.BookingPaymentRefunded.RefundContext
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.BookingTitle
  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Repo
  alias Tymeslot.Workers.TransactionalEmailDelivery

  @behaviour ExpectedJobOutcome

  # The payment is gone, a later refund's email covers this one, or the
  # recipient already raised its own alert; missing ids and a payment without
  # an attendee email are recorded.
  @payment_gone "booking_payment not found"
  @told_by_newer_job "a later refund's email names the total"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [@payment_gone, @told_by_newer_job] or
        TransactionalEmailDelivery.recipient_rejected?(reason)

  @impl Oban.Worker
  def perform(%Oban.Job{} = job),
    do: Telemetry.track_email_job(job, "send_booking_payment_refunded", fn -> run(job) end)

  defp run(%Oban.Job{args: %{"booking_payment_id" => booking_payment_id}} = job) do
    case BookingPayments.get_payment(booking_payment_id) do
      nil ->
        Logger.warning("Refund email skipped: booking_payment not found",
          booking_payment_id: booking_payment_id
        )

        {:discard, @payment_gone}

      %BookingPaymentSchema{} = payment ->
        cond do
          MeetingPayments.refunds_made_cents(payment) == 0 ->
            Logger.info("Refund email skipped: no refund recorded on booking_payment",
              booking_payment_id: booking_payment_id
            )

            :ok

          # Asked after the total was read: a refund and its job commit
          # together, so a total that has the later refund in it comes with
          # the job that will tell of it.
          Jobs.newer_job?(__MODULE__, %{"booking_payment_id" => booking_payment_id}, job) ->
            {:discard, @told_by_newer_job}

          true ->
            send_email(payment, job)
        end
    end
  end

  defp run(%Oban.Job{args: args}) do
    Logger.error("SendBookingPaymentRefunded missing booking_payment_id",
      args: LogFormat.reason(args)
    )

    {:discard, "missing booking_payment_id"}
  end

  defp send_email(payment, job) do
    with {:ok, _details, sender} <- prepare_sender(payment),
         {:ok, context} <- build_context(payment) do
      context = %{context | email_sender: sender}
      DeliveryClaims.once(job, "refund_email", fn -> deliver(context, payment, job) end)
    else
      {:error, :missing_attendee_email} ->
        Logger.warning("Refund email skipped: booking_payment has no attendee_email",
          booking_payment_id: payment.id
        )

        {:discard, "missing attendee_email"}

      {:error, reason} ->
        TransactionalEmailDelivery.handle_failure(reason, "Refund sender resolution failed", job,
          booking_payment_id: payment.id
        )
    end
  end

  defp deliver(context, payment, job) do
    context
    |> BookingPaymentRefunded.render()
    |> TransactionalEmailDelivery.deliver(
      job,
      "Refund email delivery failed",
      [booking_payment_id: payment.id],
      sender: context.email_sender
    )
  end

  # A payment deliberately retains its host ID after meeting/account deletion.
  # A host who has left keeps no sending identity (their settings go with the
  # account), and an orphaned retention row must never recover credentials or
  # infer an owner from a recycled email address, so the attendee is told about
  # their refund from the platform sender.
  defp prepare_sender(%BookingPaymentSchema{host_user_id: id, host_deleted_at: nil})
       when is_integer(id) and id > 0 do
    case Auth.get_user(id) do
      {:ok, _host} -> BookingDelivery.prepare(%{organizer_user_id: id})
      {:error, :not_found} -> platform_sender()
    end
  end

  defp prepare_sender(_payment), do: platform_sender()

  defp platform_sender, do: {:ok, %{}, Sender.platform()}

  defp build_context(%BookingPaymentSchema{attendee_email: email}) when email in [nil, ""],
    do: {:error, :missing_attendee_email}

  defp build_context(%BookingPaymentSchema{} = payment) do
    # A series payment is named after its first session.
    meeting = payment |> BookingPayments.meetings_for_payment() |> List.first()
    refunded = MeetingPayments.refunds_made_cents(payment)
    locale = booker_locale(payment, meeting)
    address_form = GuestAddress.for_host(payment.host_user_id)

    context = %RefundContext{
      attendee_email: payment.attendee_email,
      attendee_name: payment.attendee_name,
      host_email: payment.host_email,
      host_name: payment.host_name,
      meeting_title: meeting_title(meeting, payment, locale, address_form),
      amount_cents: payment.amount_cents,
      refunded_amount_cents: refunded,
      currency: payment.currency,
      is_full_refund?: refunded >= payment.amount_cents,
      locale: locale,
      address_form: address_form,
      abuse_report_url: ReportLine.for_host(payment.host_user_id, meeting: meeting && meeting.id)
    }

    {:ok, context}
  end

  # The refund notice goes to the booker, so the booking is named from their
  # side, "<meeting type> with <host>", in their language. The stored title
  # names the booker instead, being the host's calendar event.
  defp meeting_title(meeting, payment, locale, address_form) do
    case meeting_type_name(meeting, payment) do
      nil ->
        nil

      type ->
        RecipientLocale.with_guest(locale, address_form, fn ->
          title_with_host(type, payment.host_name)
        end)
    end
  end

  # A seat's payment belongs to one booker on a group meeting, whose own
  # `attendee_locale` is the first booker's (or the default, for a session the
  # host planned). The seat's language is its participant's, or its hold's
  # while the seat was never confirmed.
  defp booker_locale(%BookingPaymentSchema{seat_payment: true} = payment, meeting) do
    case Repo.preload(payment, [:participant, :seat_hold]) do
      %{participant: %{locale: locale}} when is_binary(locale) ->
        RecipientLocale.attendee_locale(%{attendee_locale: locale})

      %{seat_hold: %{locale: locale}} when is_binary(locale) ->
        RecipientLocale.attendee_locale(%{attendee_locale: locale})

      _payment ->
        RecipientLocale.attendee_locale(meeting)
    end
  end

  defp booker_locale(_payment, meeting), do: RecipientLocale.attendee_locale(meeting)

  defp meeting_type_name(%{meeting_type: type}, _payment) when is_binary(type) and type != "",
    do: type

  defp meeting_type_name(_meeting, %{meeting_type_name: type})
       when is_binary(type) and type != "",
       do: type

  defp meeting_type_name(_meeting, _payment), do: nil

  defp title_with_host(type, host) when is_binary(host) and host != "",
    do: BookingTitle.render(type, host)

  defp title_with_host(type, _host), do: type
end
