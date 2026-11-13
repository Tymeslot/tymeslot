defmodule Tymeslot.Emails.Templates.CustomSenderChangedTest do
  # async: false: `:shared_test_process` is global, and the job test swaps the
  # email service for the real one.
  use Tymeslot.DataCase, async: false

  @moduletag :emails

  import Mox
  import Oban.Testing, only: [perform_job: 3]
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Templates.CustomSenderChanged
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Repo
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

    test "has a sentence for every change it accepts" do
      sentences =
        for change <- CustomSenderChanged.changes() do
          CustomSenderChanged.render(@user, change, @at).text_body
          |> String.split("\n")
          |> Enum.find(&(&1 =~ "The custom sender for your booking emails was"))
        end

      assert Enum.all?(sentences)
      assert length(Enum.uniq(sentences)) == length(CustomSenderChanged.changes())
    end

    test "comes from the platform sender" do
      assert CustomSenderChanged.render(@user, "added", @at).from == MjmlEmail.base_email().from
    end

    test "renders in the user's locale" do
      english = CustomSenderChanged.render(@user, "updated", @at)
      german = CustomSenderChanged.render(%{@user | locale: "de"}, "updated", @at)

      refute german.subject == english.subject
    end
  end

  describe "the changed notice job" do
    setup do
      stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
      Application.put_env(:swoosh, :shared_test_process, self())
      on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
    end

    test "emails the owner the change in their timezone, without host or username" do
      freeze_clock(@at)
      owner = insert(:user, email: "owner@example.com")
      insert(:profile, user: owner, timezone: "Asia/Tokyo")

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
                   "action" => "send_custom_sender_changed",
                   "user_id" => owner.id,
                   "change" => "updated"
                 },
                 repo: Repo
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
  end
end
