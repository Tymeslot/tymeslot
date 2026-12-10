defmodule Tymeslot.Emails.Templates.BookingPaymentRefundedTest do
  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :payments

  alias Tymeslot.Emails.Templates.BookingPaymentRefunded
  alias Tymeslot.Emails.Templates.BookingPaymentRefunded.RefundContext
  alias Tymeslot.EmailSending.Sender

  defp build_context(overrides \\ %{}) do
    defaults = %{
      attendee_email: "alice@example.com",
      attendee_name: "Alice",
      host_name: "Bob Host",
      meeting_title: "Discovery Call",
      amount_cents: 5000,
      refunded_amount_cents: 5000,
      currency: "eur",
      is_full_refund?: true,
      locale: "en"
    }

    struct!(RefundContext, Map.merge(defaults, overrides))
  end

  describe "render/1 for full refund" do
    test "subject mentions the refund amount" do
      email = BookingPaymentRefunded.render(build_context())
      assert email.subject =~ "Refund Issued"
      assert email.subject =~ "€50.00"
    end

    test "delivers to the attendee" do
      email = BookingPaymentRefunded.render(build_context())
      assert email.to == [{"Alice", "alice@example.com"}]
    end

    test "html and text bodies show full-refund copy" do
      email = BookingPaymentRefunded.render(build_context())

      assert email.text_body =~ "REFUND ISSUED"
      assert email.text_body =~ "refunded in full"
      assert email.text_body =~ "€50.00"
      assert email.text_body =~ "Discovery Call"
      assert email.text_body =~ "5–10 business days"
      assert email.text_body =~ "Bob Host"

      assert email.html_body =~ "Refunded"
      assert email.html_body =~ "Your payment was refunded"
      assert email.html_body =~ "€50.00"
      assert email.html_body =~ "Discovery Call"
    end
  end

  describe "render/1 for partial refund" do
    test "subject and body reference partial refund" do
      ctx =
        build_context(%{
          refunded_amount_cents: 2000,
          amount_cents: 5000,
          is_full_refund?: false
        })

      email = BookingPaymentRefunded.render(ctx)

      assert email.subject =~ "Partial Refund"
      assert email.subject =~ "€20.00"
      assert email.text_body =~ "€20.00"
      assert email.text_body =~ "€50.00"
      refute email.text_body =~ "in full"
      assert email.html_body =~ "partial refund"
    end
  end

  describe "render/1 with missing optional fields" do
    test "drops the personal greeting when attendee_name is nil" do
      ctx = build_context(%{attendee_name: nil})
      email = BookingPaymentRefunded.render(ctx)

      assert email.to == [{"", "alice@example.com"}]
      refute email.text_body =~ "Hi there"
      refute email.text_body =~ "Hi ,"
      assert email.text_body =~ "Hi, "
    end

    test "does not include meeting line when meeting_title is nil" do
      ctx = build_context(%{meeting_title: nil})
      email = BookingPaymentRefunded.render(ctx)

      refute email.text_body =~ "Meeting:"
    end

    test "uses fallback host name when host_name is nil" do
      ctx = build_context(%{host_name: nil})
      email = BookingPaymentRefunded.render(ctx)

      assert email.text_body =~ "your host"
    end
  end

  describe "render/1 with non-English locale" do
    test "subject and body translate to German" do
      ctx = build_context(%{locale: "de"})
      email = BookingPaymentRefunded.render(ctx)

      assert email.subject == "Rückerstattung veranlasst – 50,00\u00A0€"
      assert email.html_body =~ "Rückerstattung"
      assert email.text_body =~ "Rückerstattung"
      assert String.length(email.html_body) > 100
    end
  end

  describe "render/1 Reply-To" do
    test "uses the selected brand while replies continue to reach the booking host" do
      sender = %Sender{
        kind: :custom_sender,
        owner_id: 123,
        settings_id: 456,
        revision: 1,
        from_name: "Custom brand",
        from_address: "refunds@brand.example.com"
      }

      email =
        BookingPaymentRefunded.render(
          build_context(%{host_email: "bob@example.com", email_sender: sender})
        )

      assert email.from == {"Custom brand", "refunds@brand.example.com"}
      assert email.reply_to == {"Bob Host", "bob@example.com"}
    end

    test "replies to the host, from the instance's address" do
      email = BookingPaymentRefunded.render(build_context(%{host_email: "bob@example.com"}))

      assert email.reply_to == {"Bob Host", "bob@example.com"}
      assert {_name, address} = email.from
      assert address == Application.get_env(:tymeslot, :email)[:from_email]
    end

    test "carries no Reply-To when the host's address is unknown" do
      email = BookingPaymentRefunded.render(build_context(%{host_email: nil}))

      assert email.reply_to == nil
    end
  end
end
