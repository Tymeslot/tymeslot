defmodule Tymeslot.EmailSending.Google.DeliveryTest do
  @moduledoc """
  Sends booking emails through a connected Google account, down to the requests
  Google receives, and what each of its refusals means for the job and the
  owner. The send pipeline every provider shares is covered by
  `Tymeslot.EmailSending.Microsoft.DeliveryTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration

  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.DirectEmailSends
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Swoosh.{Attachment, Email}
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Workers.EmailWorker

  @send_path "/gmail/v1/users/me/messages/send"
  @token_path "/token"

  setup :offer_google_sending
  setup :allow_direct_sends

  setup do
    %{owner: insert(:user)}
  end

  test "a booking of the owner is sent through Gmail as the message Tymeslot built",
       %{owner: owner} do
    test_pid = self()
    saved_google_identity(owner)

    stub_provider(%{
      @send_path => fn conn ->
        content_type = Conn.get_req_header(conn, "content-type")
        send(test_pid, {:message, content_type, Jason.decode!(conn.assigns.raw_body)})
        ReqTest.json(conn, %{"id" => "message-1"})
      end
    })

    assert {:ok, %Sender{method: :google} = sender} =
             EmailSending.resolve_booking_sender(%{organizer_user_id: owner.id})

    assert {:ok, :accepted} = sender |> invitation() |> Delivery.deliver(sender: sender)

    assert_received {:provider_request, "POST", @send_path, _params, "Bearer stored-access-token"}
    assert_received {:message, ["application/json" <> _charset], %{"raw" => encoded}}

    mime = Base.url_decode64!(encoded)
    assert mime =~ ~r/^From: .*<host@example\.com>/m
    assert mime =~ ~r/^To: guest@example\.net/m
    assert mime =~ ~r/^Bcc: copy@example\.net/m
    assert mime =~ ~r/Content-Type: text\/calendar;[^\r]*(\r\n\s[^\r]*)*method="?REQUEST/
  end

  test "an expired token is refreshed with Google's client, keeping the refresh token",
       %{owner: owner} do
    stub_provider(%{
      @token_path => %{"access_token" => "fresh-access-token", "expires_in" => 3600},
      @send_path => %{"id" => "message-1"}
    })

    sender = sender(owner, token_expires_at: DateTime.utc_now())
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)

    assert_received {:provider_request, "POST", @token_path, params, nil}

    assert %{"client_id" => "google-client", "refresh_token" => "stored-refresh-token"} = params
    refute Map.has_key?(params, "scope")
    assert_received {:provider_request, "POST", @send_path, _params, "Bearer fresh-access-token"}

    assert SendingIdentitySchema.decrypt_token(identity(owner), :refresh_token) ==
             {:ok, "stored-refresh-token"}
  end

  test "access the owner withdrew at Google asks them to reconnect", %{owner: owner} do
    stub_provider(%{
      @token_path => fn conn ->
        conn |> Conn.put_status(400) |> ReqTest.json(%{"error" => "invalid_grant"})
      end
    })

    sender = sender(owner, token_expires_at: DateTime.utc_now())

    assert {:error, :reconnect_required} = sender |> email() |> Delivery.deliver(sender: sender)
    refute_received {:provider_request, _method, @send_path, _params, _authorization}
    assert status(owner) == "reconnect_required"
  end

  for {name, status, reason, message, result, reported} <- [
        {"a token refused early", 401, "authError", "Invalid Credentials", :access_token_rejected,
         :healthy},
        {"too many requests", 429, "rateLimitExceeded", "Too many", :rate_limited, :healthy},
        {"a quota refused with 403", 403, "userRateLimitExceeded", "Quota", :rate_limited,
         :healthy},
        {"the app's daily quota", 403, "dailyLimitExceeded", "Limit", :rate_limited, :healthy},
        {"a permission taken back", 403, "insufficientPermissions", "Insufficient Permission",
         :reconnect_required, "reconnect_required"},
        {"an organisation's policy", 403, "domainPolicy", "Disabled", :delivery_failed,
         "delivery_failed"},
        {"a malformed message", 400, "invalidArgument", "Invalid From header", :delivery_failed,
         "delivery_failed"},
        {"an outage", 503, "backendError", "Backend Error", :provider_unavailable,
         "provider_unavailable"}
      ] do
    test "#{name} is #{result}", %{owner: owner} do
      stub_refusal(unquote(status), unquote(reason), unquote(message))
      sender = sender(owner)

      assert {:error, unquote(result)} = sender |> email() |> Delivery.deliver(sender: sender)
      assert status(owner) == unquote(reported)
    end
  end

  # The job waits as for any rate limit, but the limit can outlast its retries,
  # so the owner has to hear of it.
  test "the account's own sending limit is retried, and its owner told", %{owner: owner} do
    stub_refusal(
      429,
      "userRateLimitExceeded",
      "User-rate limit exceeded.  Retry after 2026-12-23T08:00:00.000Z (Mail sending)"
    )

    sender = sender(owner)

    for _attempt <- 1..4 do
      assert {:error, :rate_limited} = sender |> email() |> Delivery.deliver(sender: sender)
    end

    assert status(owner) == "sending_limit_reached"

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_custom_sender_failing", "category" => "sending_limit_reached"}
    )

    stub_provider(%{@send_path => %{"id" => "message-1"}})
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)
    assert status(owner) == :healthy
  end

  test "a refused recipient is final and says nothing about the account", %{owner: owner} do
    stub_refusal(400, "invalidArgument", "Invalid To header")
    sender = sender(owner)

    assert {:error, {:recipient_rejected, %{reason: :recipient_rejected}}} =
             sender |> email() |> Delivery.deliver(sender: sender)

    assert status(owner) == :healthy
  end

  test "a gateway timeout may have sent the email", %{owner: owner} do
    stub_refusal(504, "backendError", "Gateway Timeout")
    sender = sender(owner)

    assert {{:error, {:ambiguous, :ambiguous_timeout}}, true} =
             Delivery.with_ambiguous_timeouts(:retry_once, fn ->
               sender |> email() |> Delivery.deliver(sender: sender)
             end)
  end

  defp stub_refusal(status, reason, message) do
    stub_provider(%{
      @send_path => fn conn ->
        conn
        |> Conn.put_status(status)
        |> ReqTest.json(%{
          "error" => %{
            "code" => status,
            "message" => message,
            "errors" => [%{"domain" => "global", "reason" => reason, "message" => message}]
          }
        })
      end
    })
  end

  defp sender(owner, overrides \\ []),
    do: owner |> saved_google_identity(overrides) |> Sender.from_settings()

  defp identity(owner), do: Repo.get_by!(SendingIdentitySchema, user_id: owner.id)

  defp status(owner), do: identity(owner).last_error || :healthy

  defp email(sender) do
    Email.new()
    |> Email.from({sender.from_name, sender.from_address})
    |> Email.to("guest@example.net")
    |> Email.subject("Your booking")
    |> Email.text_body("Your booking details.")
  end

  defp invitation(sender) do
    ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nEND:VCALENDAR\r\n"

    sender
    |> email()
    |> Email.bcc("copy@example.net")
    |> Email.html_body("<p>Your booking details.</p>")
    |> Email.attachment(
      Attachment.new({:data, ics},
        filename: "invite.ics",
        content_type: "text/calendar; charset=utf-8; method=REQUEST"
      )
    )
  end
end
