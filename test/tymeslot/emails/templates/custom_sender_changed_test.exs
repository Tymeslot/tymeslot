defmodule Tymeslot.Emails.Templates.CustomSenderChangedTest do
  # async: false: `:shared_test_process` is global, and the job test swaps the
  # email service for the real one.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag sync: :mailbox

  import Tymeslot.Test.DirectEmailSends

  setup :allow_direct_sends

  import Mox
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Templates.CustomSenderChanged
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Notifications.EmailHandlers
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  @user %{id: nil, name: "Ada", email: "ada@example.com", locale: "en"}
  @at ~U[2026-11-13 09:30:00Z]

  describe "CustomSenderChanged.render/3" do
    test "says what changed and when, and links to the settings" do
      email = CustomSenderChanged.render(@user, "deleted", @at)

      assert email.subject == "Your email sending settings were changed"
      assert email.to == [{"Ada", "ada@example.com"}]
      assert email.text_body =~ "The custom sender for your booking emails was deleted on "
      assert email.text_body =~ "2026"
      assert email.text_body =~ "If this was you, there's nothing to do."
      assert email.text_body =~ "change your Tymeslot password"

      for body <- [email.html_body, email.text_body] do
        assert body =~ "/dashboard/settings#email-sending-settings"
      end
    end

    test "has a sentence for every change an owner can make" do
      sentences =
        for change <- CustomSenderChanged.owner_changes() do
          CustomSenderChanged.render(@user, change, @at).text_body
          |> String.split("\n")
          |> Enum.find(&(&1 =~ "The custom sender for your booking emails was"))
        end

      assert Enum.all?(sentences)
      assert length(Enum.uniq(sentences)) == length(CustomSenderChanged.owner_changes())
    end

    test "a purge by the operator asks the owner to act, not to check it was them" do
      email = CustomSenderChanged.render(@user, "purged", @at)

      assert email.subject == "The credentials for your custom sender were removed"

      for body <- [email.html_body, email.text_body] do
        assert body =~ "the operator of this Tymeslot instance removed the stored credentials"
        assert body =~ "Your booking emails are being sent by Tymeslot"
        assert body =~ "then set up custom sending again"
        assert body =~ "/dashboard/settings#email-sending-settings"
        refute body =~ "If this was you"
        refute body =~ "change your Tymeslot password"
      end
    end

    test "comes from the platform sender" do
      assert CustomSenderChanged.render(@user, "added", @at).from == MjmlEmail.base_email().from
    end

    test "renders in the user's locale" do
      english = CustomSenderChanged.render(@user, "updated", @at)
      german = CustomSenderChanged.render(%{@user | locale: "de"}, "updated", @at)

      refute german.subject == english.subject
    end

    # German goes on in lower case after "Hallo Ada,"; the preview line stands
    # on its own.
    test "starts the German lead in lower case after the greeting, not in the preview" do
      german = %{@user | locale: "de"}

      for {change, rest} <- [
            {"updated", "er eigene Absender für Ihre Buchungs-E-Mails"},
            {"purged", "us Sicherheitsgründen hat der Betreiber"},
            {"purged_google", "us Sicherheitsgründen hat der Betreiber"}
          ] do
        email = CustomSenderChanged.render(german, change, @at)
        initial = if change == "updated", do: "d", else: "a"

        assert email.text_body =~ "Hallo Ada,\n\n#{initial}#{rest}"
        assert email.html_body =~ "#{initial}#{rest}"
        assert email.html_body =~ "#{String.upcase(initial)}#{rest}"
      end
    end
  end

  describe "the changed notice job" do
    setup do
      stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
      Application.put_env(:swoosh, :shared_test_process, self())
      on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
    end

    test "emails the owner the change in their timezone, without host or username" do
      owner = insert(:user, email: "owner@example.com")
      insert(:profile, user: owner, timezone: "Asia/Tokyo")

      EmailSendingTestHelpers.saved_smtp_settings(owner, %{
        "host" => "smtp.mailhost-secret.example",
        "username" => "login-secret",
        "password" => "password-secret",
        "from_address" => "bookings@owner.example",
        "from_name" => "Owner brand"
      })

      args = %{
        "action" => "send_custom_sender_changed",
        "user_id" => owner.id,
        "change" => "updated"
      }

      assert :ok =
               EmailHandlers.execute_email_action(
                 "send_custom_sender_changed",
                 args,
                 %Oban.Job{args: args, inserted_at: @at}
               )

      assert_received {:email, email}
      assert [{_name, "owner@example.com"}] = email.to
      assert email.subject == "Your email sending settings were changed"
      assert email.text_body =~ "was updated on "
      # 09:30 UTC is 18:30 in Tokyo.
      assert email.text_body =~ ~r/18:30|6:30/

      for body <- [email.html_body, email.text_body],
          secret <- ~w(mailhost-secret login-secret password-secret bookings@owner.example) do
        refute body =~ secret
      end
    end

    test "the owner's path refuses a purge notice, which only the operator purge sends" do
      owner = insert(:user)

      assert {:error, :unknown_change} =
               EmailScheduler.schedule_custom_sender_changed(owner.id, "purged")

      assert all_enqueued(worker: EmailWorker) == []
    end

    test "dates the change by when its job was inserted, not when it was sent" do
      owner = insert(:user, email: "owner@example.com")
      assert :ok = EmailScheduler.schedule_custom_sender_changed(owner.id, "deleted")

      assert [job] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_custom_sender_changed"}
               )

      # A send delayed by years still reports the moment of the change.
      freeze_clock(~U[2031-06-01 12:00:00Z])
      assert :ok = EmailWorker.perform(job)

      assert_received {:email, email}
      assert email.text_body =~ "was deleted on "
      assert email.text_body =~ Integer.to_string(job.inserted_at.year)
      refute email.text_body =~ "2031"
    end
  end
end
