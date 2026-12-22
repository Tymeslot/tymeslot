defmodule Tymeslot.Emails.Templates.CustomSenderFailingTest do
  # async: false: `:shared_test_process` is global, and the job test swaps the
  # email service for the real one.
  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag sync: :mailbox

  import Mox
  import Oban.Testing, only: [perform_job: 3]

  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Templates.CustomSenderFailing
  alias Tymeslot.EmailSending.DeliveryStatus
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  @user %{id: nil, name: "Ada", email: "ada@example.com", locale: "en"}

  describe "CustomSenderFailing.render/2" do
    test "says the booking emails are not sent, why, and links to the settings" do
      email = CustomSenderFailing.render(@user, "authentication_failed")

      assert email.subject == "Your booking emails are not being sent"
      assert email.to == [{"Ada", "ada@example.com"}]

      for body <- [email.html_body, email.text_body] do
        assert body =~ "/dashboard/settings#email-sending-settings"
      end

      assert email.text_body =~
               "Tymeslot could not send your booking emails through your email provider (the server refused the username or password)."

      assert email.text_body =~
               "your guests will not receive confirmations, reminders or cancellations"
    end

    test "comes from the platform sender" do
      email = CustomSenderFailing.render(@user, "tls_required")

      assert email.from == MjmlEmail.base_email().from
    end

    test "gives every other stored code a reason of its own" do
      codes = DeliveryStatus.codes() -- ["delivery_failed"]

      reasons =
        for code <- ["delivery_failed" | codes] do
          email = CustomSenderFailing.render(@user, code)
          [_text, reason] = Regex.run(~r/email provider \((.+)\)\./, email.text_body)
          reason
        end

      assert length(codes) > 1
      assert Enum.uniq(reasons) == reasons
    end

    test "asks for the account to be connected again only when that is the fix" do
      lost = CustomSenderFailing.render(@user, "reconnect_required")
      assert lost.text_body =~ "your provider no longer accepts Tymeslot's access"
      assert lost.text_body =~ "connect your account again"

      outage = CustomSenderFailing.render(@user, "provider_unavailable")
      assert outage.text_body =~ "your provider is not accepting messages at the moment"
      refute outage.text_body =~ "connect your account again"
    end

    test "describes an unknown stored code generically" do
      email = CustomSenderFailing.render(@user, "smtp.example.com said 535")

      assert email.text_body =~ "(the server refused the message)"
      refute email.text_body =~ "smtp.example.com"
    end

    test "renders in the user's locale" do
      english = CustomSenderFailing.render(@user, "dns_failed")
      german = CustomSenderFailing.render(%{@user | locale: "de"}, "dns_failed")

      refute german.subject == english.subject
      refute german.text_body =~ "the server's address could not be found"
    end
  end

  describe "the failing notice job" do
    setup do
      stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
      Application.put_env(:swoosh, :shared_test_process, self())
      on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
    end

    test "emails the owner without their host or username" do
      owner = insert(:user, email: "owner@example.com")

      EmailSendingTestHelpers.saved_smtp_settings(owner, %{
        "host" => "smtp.mailhost-secret.example",
        "username" => "login-secret",
        "password" => "password-secret",
        "from_address" => "bookings@owner.example",
        "from_name" => "Owner brand"
      })

      assert :ok =
               perform_job(
                 EmailWorker,
                 %{
                   "action" => "send_custom_sender_failing",
                   "user_id" => owner.id,
                   "category" => "authentication_failed"
                 },
                 repo: Repo
               )

      assert_received {:email, email}
      assert [{_name, "owner@example.com"}] = email.to
      assert email.subject == "Your booking emails are not being sent"

      for body <- [email.html_body, email.text_body],
          secret <- ~w(mailhost-secret login-secret password-secret bookings@owner.example) do
        refute body =~ secret
      end
    end
  end
end
