defmodule Tymeslot.EmailSending.Microsoft.BookingRoutingTest do
  @moduledoc """
  A booking's confirmation job of an organiser with a connected Microsoft
  account, from the queued job to the messages Microsoft receives. Only
  Microsoft's endpoints are scripted: the worker, the sender lookup, the
  templates and the delivery claims are the real ones.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Workers.EmailWorker

  @send_path "/v1.0/me/sendMail"
  @token_path "/common/oauth2/v2.0/token"

  setup :offer_microsoft_sending

  setup do
    with_scoped_config(:tymeslot, email_service_module: EmailService)

    owner = insert(:user)
    insert(:profile, user: owner)
    saved_microsoft_identity(owner)

    meeting =
      insert(:meeting,
        organizer_user_id: owner.id,
        organizer_email: owner.email,
        organizer_email_sent: false,
        attendee_email_sent: false
      )

    %{meeting: meeting, job: confirmation_job(meeting)}
  end

  test "both confirmations leave through the account, the attendee's with its invitation",
       %{meeting: meeting, job: job} do
    stub_microsoft(fn _authorization -> :accept end)

    assert :ok = EmailWorker.perform(%{job | attempt: 1})

    sent = sent_messages()

    assert sent |> Map.keys() |> Enum.sort() ==
             Enum.sort([meeting.organizer_email, meeting.attendee_email])

    for {_recipient, [mime]} <- sent do
      assert mime =~ ~r/^From: .*<host@example\.com>/m
    end

    [invitation] = sent[meeting.attendee_email]
    assert invitation =~ ~r/^Content-Type: text\/calendar/m

    # Nothing goes out from the platform beside them.
    refute_received {:email, _platform_email}

    stored = Repo.reload!(meeting)
    assert {stored.organizer_email_sent, stored.attendee_email_sent} == {true, true}
  end

  test "a token refused early costs a retry, and nobody a second copy",
       %{meeting: meeting, job: job} do
    stub_microsoft(fn
      ["Bearer fresh-access-token"] -> :accept
      _stored_token -> :refuse
    end)

    assert {:error, _reason} = EmailWorker.perform(%{job | attempt: 1})
    assert :ok = EmailWorker.perform(%{job | attempt: 2})
    assert :ok = EmailWorker.perform(%{job | attempt: 3})

    assert Map.new(sent_messages(), fn {recipient, copies} -> {recipient, length(copies)} end) ==
             %{meeting.organizer_email => 1, meeting.attendee_email => 1}

    refute_received {:email, _platform_email}
  end

  defp confirmation_job(meeting) do
    %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
    |> EmailWorker.new()
    |> Oban.insert!()
  end

  # `answer` decides on the Authorization header; each accepted message is
  # reported to the test.
  defp stub_microsoft(answer) do
    test_pid = self()

    stub_provider(%{
      @token_path => %{
        "access_token" => "fresh-access-token",
        "refresh_token" => "rotated-refresh-token",
        "expires_in" => 3600
      },
      @send_path => fn conn ->
        case answer.(Conn.get_req_header(conn, "authorization")) do
          :accept ->
            send(test_pid, {:accepted, Base.decode64!(conn.assigns.raw_body)})
            Conn.send_resp(conn, 202, "")

          :refuse ->
            conn
            |> Conn.put_status(401)
            |> ReqTest.json(%{"error" => %{"code" => "InvalidAuthenticationToken"}})
        end
      end
    })
  end

  # The accepted messages by the address in their To header.
  defp sent_messages(messages \\ []) do
    receive do
      {:accepted, mime} -> sent_messages([mime | messages])
    after
      0 -> Enum.group_by(messages, &recipient/1)
    end
  end

  defp recipient(mime) do
    [_header, address] = Regex.run(~r/^To: (?:.*<)?([^<>\s]+@[^<>\s]+?)>?\r?$/m, mime)
    address
  end
end
