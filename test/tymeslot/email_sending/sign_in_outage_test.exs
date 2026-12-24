defmodule Tymeslot.EmailSending.SignInOutageTest do
  @moduledoc """
  A booking's confirmation job of an organiser whose connected account needs a
  new access token while the provider gives none: during an outage of its token
  endpoint, while it refuses this deployment's OAuth app, and once the organiser
  has withdrawn their access; and what becomes of it when the booking is
  cancelled or over by the time the provider gives one again.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]
  import Tymeslot.TestMocks, only: [setup_calendar_mocks: 0]

  alias Ecto.Changeset
  alias Oban.Job
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Workers.EmailWorker

  @send_path "/v1.0/me/sendMail"
  @token_path "/common/oauth2/v2.0/token"

  setup :offer_microsoft_sending

  setup do
    with_scoped_config(:tymeslot, email_service_module: EmailService)

    owner = insert(:user)
    insert(:profile, user: owner)
    identity = saved_microsoft_identity(owner, token_expires_at: DateTime.utc_now())

    meeting =
      insert(:meeting,
        organizer_user_id: owner.id,
        organizer_email: owner.email,
        organizer_email_sent: false,
        attendee_email_sent: false
      )

    job =
      %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      |> EmailWorker.new()
      |> Oban.insert!()

    %{identity: identity, meeting: meeting, job: job}
  end

  test "a ten-minute outage delays the confirmations and costs no attempt", context do
    stub_token_endpoint(503, %{"error" => "temporarily_unavailable"})

    assert waited_seconds(context.job, 2) >= 600
    assert Repo.reload!(context.identity).last_error == "provider_unavailable"

    assert_sent_once_tokens_are_issued(context)
  end

  test "an expired app secret delays them until the operator replaces it, a day later", context do
    stub_token_endpoint(401, %{"error" => "invalid_client"})

    assert waited_seconds(context.job, 10) >= 24 * 60 * 60

    assert_sent_once_tokens_are_issued(context)
    assert Repo.reload!(context.identity).last_error == nil
  end

  test "withdrawn access is not waited out, as only the organiser can restore it", context do
    stub_token_endpoint(400, %{"error" => "invalid_grant"})

    assert %{failure: 1, snoozed: 0} = run_job()
    assert %{state: "retryable", errors: [_error]} = Repo.reload!(context.job)
    assert Repo.reload!(context.identity).last_error == "reconnect_required"
  end

  describe "a booking that changed while its confirmation waited" do
    setup context do
      stub_token_endpoint(401, %{"error" => "invalid_client"})
      waited_seconds(context.job, 3)
      :ok
    end

    test "is not confirmed once cancelled; the cancellation goes out instead", context do
      setup_calendar_mocks()
      assert {:ok, %{status: :cancelled}} = Cancel.execute(context.meeting, caller: :organizer)
      issue_tokens()

      Oban.drain_queue(queue: :emails, with_scheduled: true)

      # One copy each, of the cancellation.
      assert_told_once(context.meeting)
      assert %{state: "discarded"} = Repo.reload!(context.job)

      assert [%{state: "completed"}] =
               Repo.all(from(j in Job, where: j.args["action"] == "send_cancellation_emails"))
    end

    test "is not confirmed once it is over", context do
      ended_at = DateTime.add(DateTime.utc_now(:second), -1, :hour)

      context.meeting
      |> Changeset.change(start_time: DateTime.add(ended_at, -1, :hour), end_time: ended_at)
      |> Repo.update!()

      issue_tokens()

      Oban.drain_queue(queue: :emails, with_scheduled: true)
      refute_received {:accepted, _recipient}
      assert %{state: "discarded"} = Repo.reload!(context.job)
    end
  end

  # How long the job waits over its next `runs` runs, each of which must end in
  # a wait.
  defp waited_seconds(job, runs) do
    Enum.sum_by(1..runs, fn _run ->
      assert %{snoozed: 1, failure: 0, discard: 0} = run_job()
      DateTime.diff(Repo.reload!(job).scheduled_at, DateTime.utc_now()) + 1
    end)
  end

  defp assert_sent_once_tokens_are_issued(%{meeting: meeting, job: job}) do
    refute_received {:accepted, _recipient}
    issue_tokens()

    assert %{snoozed: 0, failure: 0, discard: 0} = run_job()
    assert %{state: "completed", attempt: 1, errors: []} = Repo.reload!(job)

    assert_told_once(meeting)

    # The organiser is told; the booking's own emails never leave from the platform.
    assert_received {:email, %{subject: "Your booking emails are not being sent"}}
    refute_received {:email, _platform_email}
  end

  defp assert_told_once(meeting) do
    assert Enum.sort(recipients()) == Enum.sort([meeting.organizer_email, meeting.attendee_email])
  end

  defp issue_tokens do
    stub_provider(%{
      @token_path => %{
        "access_token" => "fresh-access-token",
        "refresh_token" => "rotated-refresh-token",
        "expires_in" => 3600
      },
      @send_path => accept_and_report(self())
    })
  end

  defp stub_token_endpoint(status, body) do
    stub_provider(%{
      @token_path => fn conn -> conn |> Conn.put_status(status) |> ReqTest.json(body) end,
      @send_path => accept_and_report(self())
    })
  end

  defp accept_and_report(test_pid) do
    fn conn ->
      mime = Base.decode64!(conn.assigns.raw_body)
      [_line, recipient] = Regex.run(~r/^To: (?:.*<)?([^<>\s]+@[^<>\s]+?)>?\r?$/m, mime)
      send(test_pid, {:accepted, recipient})
      Conn.send_resp(conn, 202, "")
    end
  end

  # One run of the job, whenever it was snoozed to, and of the notice to the
  # organiser that their email is not being sent.
  defp run_job, do: Oban.drain_queue(queue: :emails, with_scheduled: true)

  defp recipients(found \\ []) do
    receive do
      {:accepted, recipient} -> recipients([recipient | found])
    after
      0 -> found
    end
  end
end
