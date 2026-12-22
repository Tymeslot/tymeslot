defmodule Tymeslot.Notifications.Email.AuthEmailsLoggingTest do
  # Lowers the global Logger level to read an info line.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :emails
  @moduletag sync: :logger

  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker

  import Tymeslot.ConfigTestHelpers

  test "sending the email change confirmations is logged once, with the account" do
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    user = insert(:user)
    insert(:profile, user: user)
    LogCapture.attach(logger_level: :info, scope: :test)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_email_change_confirmations",
               "user_id" => user.id,
               "old_email" => "old@example.com",
               "new_email" => "new@example.com"
             })

    sent =
      Enum.filter(
        LogCapture.drain(),
        &(LogCapture.message_text(&1.msg) == "Email change confirmations sent")
      )

    assert [%{meta: %{user_id: id, old_sent: true, new_sent: true}}] = sent
    assert id == user.id
  end
end
