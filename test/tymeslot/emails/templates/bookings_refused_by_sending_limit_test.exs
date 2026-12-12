defmodule Tymeslot.Emails.Templates.BookingsRefusedBySendingLimitTest do
  @moduledoc """
  The email telling an organiser that their sending limit refused a booking
  on their pages.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :security

  import Mox
  import Oban.Testing, only: [perform_job: 3]

  alias Tymeslot.Emails.Templates.BookingsRefusedBySendingLimit
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  @user %{id: nil, name: "Ada", email: "ada@example.com", locale: "en"}

  test "says a booking was refused for its guests, and links to the dashboard" do
    email = BookingsRefusedBySendingLimit.render(@user)

    assert email.subject == "A booking on your page was refused"
    assert email.to == [{"Ada", "ada@example.com"}]

    for body <- [email.html_body, email.text_body] do
      assert body =~ ~r{/dashboard\b}
    end

    assert email.text_body =~ "would have passed your sending limit for invitations"
    assert email.text_body =~ "Bookings without guests are not affected."
  end

  test "renders in the user's locale" do
    english = BookingsRefusedBySendingLimit.render(@user)
    german = BookingsRefusedBySendingLimit.render(%{@user | locale: "de"})

    refute german.subject == english.subject
  end

  test "the job emails the owner" do
    stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
    owner = insert(:user, email: "owner@example.com")

    assert :ok =
             perform_job(
               EmailWorker,
               %{"action" => "send_bookings_refused_by_sending_limit", "user_id" => owner.id},
               repo: Repo
             )

    assert_received {:email, email}
    assert [{_name, "owner@example.com"}] = email.to
    assert email.subject == "A booking on your page was refused"
  end
end
