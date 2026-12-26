defmodule Tymeslot.EmailSending.Microsoft.DeliveryTest do
  @moduledoc """
  Sends booking emails through a connected Microsoft account, from the
  resolved sender down to the requests Microsoft receives: the message itself,
  the token refresh before it, and what each refusal means for the job and the
  owner.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.DirectEmailSends
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Swoosh.{Attachment, Email}
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Integrations.Shared.OAuth.Refresh

  @send_path "/v1.0/me/sendMail"
  @token_path "/common/oauth2/v2.0/token"
  @fresh_tokens %{
    "access_token" => "fresh-access-token",
    "refresh_token" => "rotated-refresh-token",
    "expires_in" => 3600
  }

  setup :offer_microsoft_sending
  setup :allow_direct_sends

  setup do
    %{owner: insert(:user)}
  end

  test "an invitation reaches Graph as the message Tymeslot built, its calendar part intact",
       %{owner: owner} do
    test_pid = self()

    stub_provider(%{
      @send_path => fn conn ->
        content_type = Conn.get_req_header(conn, "content-type")
        send(test_pid, {:message, content_type, conn.assigns.raw_body})
        Conn.send_resp(conn, 202, "")
      end
    })

    sender = sender(owner)
    assert {:ok, :accepted} = sender |> invitation() |> Delivery.deliver(sender: sender)

    assert_received {:provider_request, "POST", @send_path, _params, "Bearer stored-access-token"}
    assert_received {:message, ["text/plain"], encoded}

    mime = Base.decode64!(encoded)
    assert mime =~ ~r/^From: .*<host@example\.com>/m
    assert mime =~ ~r/^To: guest@example\.net/m
    assert mime =~ ~r/^Bcc: copy@example\.net/m
    assert mime =~ ~r/Content-Type: text\/calendar;[^\r]*(\r\n\s[^\r]*)*method="?REQUEST/
    assert status(owner) == :healthy
  end

  test "an expired token is refreshed, stored without a new revision, and used", %{owner: owner} do
    stub_provider(%{@token_path => @fresh_tokens, @send_path => &accept/1})
    sender = sender(owner, token_expires_at: DateTime.utc_now())

    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)

    assert_received {:provider_request, "POST", @token_path, params, nil}
    assert %{"grant_type" => "refresh_token", "refresh_token" => "stored-refresh-token"} = params
    assert params["scope"] =~ "https://graph.microsoft.com/Mail.Send"
    assert_received {:provider_request, "POST", @send_path, _params, "Bearer fresh-access-token"}

    stored = identity(owner)
    assert stored.revision == sender.revision

    assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
             {:ok, "rotated-refresh-token"}

    # The sender resolved before the refresh still sends, with the new token.
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)
    assert_received {:provider_request, "POST", @send_path, _params, "Bearer fresh-access-token"}
    refute_received {:provider_request, "POST", @token_path, _params, _authorization}
  end

  for code <- ["invalid_grant", "interaction_required", "consent_required"] do
    test "a grant refused with #{code} asks the owner to reconnect, and nothing is sent",
         %{owner: owner} do
      stub_provider(%{
        @token_path => &refuse(&1, 400, %{"error" => unquote(code)}),
        @send_path => &accept/1
      })

      sender = sender(owner, token_expires_at: DateTime.utc_now())

      assert {:error, :reconnect_required} =
               sender |> email() |> Delivery.deliver(sender: sender)

      refute_received {:provider_request, _method, @send_path, _params, _authorization}
      assert status(owner) == "reconnect_required"
    end
  end

  test "a refused OAuth client is the operator's to fix, not a reason to reconnect",
       %{owner: owner} do
    stub_provider(%{@token_path => &refuse(&1, 401, %{"error" => "invalid_client"})})
    sender = sender(owner, token_expires_at: DateTime.utc_now())

    assert {:error, :oauth_client_rejected} =
             sender |> email() |> Delivery.deliver(sender: sender)

    assert status(owner) == "provider_unavailable"
  end

  test "a failing token endpoint is an outage, not a reason to reconnect", %{owner: owner} do
    stub_provider(%{@token_path => &refuse(&1, 503, %{"error" => "temporarily_unavailable"})})
    sender = sender(owner, token_expires_at: DateTime.utc_now())

    assert {:error, :circuit_open} =
             sender |> email() |> Delivery.deliver(sender: sender)

    assert status(owner) == "provider_unavailable"
  end

  test "tokens no key can decrypt ask the owner to reconnect", %{owner: owner} do
    sender = sender(owner)

    # The account id is part of what the tokens are bound to.
    Repo.update_all(from(s in SendingIdentitySchema, where: s.id == ^sender.settings_id),
      set: [provider_account_id: "another-account"]
    )

    assert {:error, :reconnect_required} =
             sender |> email() |> Delivery.deliver(sender: sender)
  end

  test "a token refused early is refreshed for the next attempt", %{owner: owner} do
    stub_provider(%{
      @token_path => @fresh_tokens,
      @send_path => fn conn ->
        case Conn.get_req_header(conn, "authorization") do
          ["Bearer fresh-access-token"] -> accept(conn)
          _stale -> refuse(conn, 401, %{"error" => %{"code" => "InvalidAuthenticationToken"}})
        end
      end
    })

    sender = sender(owner)

    assert {:error, :access_token_rejected} =
             sender |> email() |> Delivery.deliver(sender: sender)

    # Not yet a failure the owner could act on.
    assert status(owner) == :healthy
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)
  end

  test "a token refused the moment it was issued asks the owner to reconnect", %{owner: owner} do
    stub_provider(%{
      @token_path => @fresh_tokens,
      @send_path => &refuse(&1, 401, %{"error" => %{"code" => "InvalidAuthenticationToken"}})
    })

    sender = sender(owner, token_expires_at: DateTime.utc_now())

    assert {:error, :reconnect_required} =
             sender |> email() |> Delivery.deliver(sender: sender)

    assert status(owner) == "reconnect_required"
  end

  for {name, status, code, result, reported} <- [
        {"throttling", 429, "ApplicationThrottled", :rate_limited, :healthy},
        {"an outage", 503, "ServiceUnavailable", :provider_unavailable, "provider_unavailable"},
        {"a missing permission", 403, "ErrorAccessDenied", :delivery_failed, "delivery_failed"},
        {"a malformed message", 400, "ErrorMimeContentInvalid", :delivery_failed,
         "delivery_failed"}
      ] do
    test "#{name} keeps the email for a retry", %{owner: owner} do
      stub_provider(%{
        @send_path => &refuse(&1, unquote(status), %{"error" => %{"code" => unquote(code)}})
      })

      sender = sender(owner)

      assert {:error, unquote(result)} = sender |> email() |> Delivery.deliver(sender: sender)
      assert status(owner) == unquote(reported)
    end
  end

  # The breaker opens at three failures and would then refuse every email of
  # the account for minutes.
  test "throttled sends do not stop the next one", %{owner: owner} do
    stub_provider(%{
      @send_path => &refuse(&1, 429, %{"error" => %{"code" => "ApplicationThrottled"}})
    })

    sender = sender(owner)

    for _attempt <- 1..4 do
      assert {:error, :rate_limited} = sender |> email() |> Delivery.deliver(sender: sender)
    end

    stub_provider(%{@send_path => &accept/1})
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)
  end

  test "tokens refused early do not stop the next send", %{owner: owner} do
    stub_provider(%{
      @send_path => &refuse(&1, 401, %{"error" => %{"code" => "InvalidAuthenticationToken"}})
    })

    sender = sender(owner)

    for _attempt <- 1..4 do
      assert {:error, :access_token_rejected} =
               sender |> email() |> Delivery.deliver(sender: sender)

      # As for copies sent at the same moment, all on the token they loaded.
      expire_token_at(sender, DateTime.add(DateTime.utc_now(), 3600))
    end

    stub_provider(%{@send_path => &accept/1})
    assert {:ok, :accepted} = sender |> email() |> Delivery.deliver(sender: sender)
  end

  test "an outage does stop the next sends", %{owner: owner} do
    stub_provider(%{
      @send_path => &refuse(&1, 503, %{"error" => %{"code" => "ServiceUnavailable"}})
    })

    sender = sender(owner)

    for _attempt <- 1..3 do
      assert {:error, :provider_unavailable} =
               sender |> email() |> Delivery.deliver(sender: sender)
    end

    assert {:error, :circuit_open} = sender |> email() |> Delivery.deliver(sender: sender)
  end

  test "a gateway timeout may have sent the email", %{owner: owner} do
    stub_provider(%{
      @send_path => &refuse(&1, 504, %{"error" => %{"code" => "GatewayTimeout"}})
    })

    sender = sender(owner)

    assert {{:error, {:ambiguous, :ambiguous_timeout}}, true} =
             Delivery.with_ambiguous_timeouts(:retry_once, fn ->
               sender |> email() |> Delivery.deliver(sender: sender)
             end)
  end

  test "a refused recipient is final and says nothing about the account", %{owner: owner} do
    stub_provider(%{
      @send_path => &refuse(&1, 400, %{"error" => %{"code" => "ErrorInvalidRecipients"}})
    })

    sender = sender(owner)

    assert {:error, {:recipient_rejected, %{reason: :recipient_rejected}}} =
             sender |> email() |> Delivery.deliver(sender: sender)

    assert status(owner) == :healthy
  end

  for reason <- [:timeout, :closed] do
    test "a connection lost to #{reason} after the request may have sent the email",
         %{owner: owner} do
      stub_provider(%{@send_path => &ReqTest.transport_error(&1, unquote(reason))})
      sender = sender(owner)

      assert {{:error, {:ambiguous, :ambiguous_timeout}}, true} =
               Delivery.with_ambiguous_timeouts(:retry_once, fn ->
                 sender |> email() |> Delivery.deliver(sender: sender)
               end)
    end
  end

  test "a request stopped by the send deadline may have sent the email", %{owner: owner} do
    with_scoped_config(:tymeslot, email_send_deadline_ms: 100)

    stub_provider(%{
      @send_path => fn _conn ->
        receive do
          :never -> :ok
        end
      end
    })

    sender = sender(owner)

    assert {{:error, {:ambiguous, :ambiguous_timeout}}, true} =
             Delivery.with_ambiguous_timeouts(:retry_once, fn ->
               sender |> email() |> Delivery.deliver(sender: sender)
             end)
  end

  test "a refused connection never sent the email", %{owner: owner} do
    stub_provider(%{@send_path => &ReqTest.transport_error(&1, :econnrefused)})
    sender = sender(owner)

    assert {{:error, :provider_unavailable}, false} =
             Delivery.with_ambiguous_timeouts(:retry_once, fn ->
               sender |> email() |> Delivery.deliver(sender: sender)
             end)
  end

  test "settings changed while the token was being refreshed keep their own tokens",
       %{owner: owner} do
    sender = sender(owner, token_expires_at: DateTime.utc_now())
    before = identity(owner)

    stub_provider(%{
      @token_path => fn conn ->
        Repo.update_all(from(s in SendingIdentitySchema, where: s.id == ^sender.settings_id),
          set: [revision: 2, tested_revision: 2]
        )

        ReqTest.json(conn, @fresh_tokens)
      end
    })

    assert {:error, :settings_changed} = sender |> email() |> Delivery.deliver(sender: sender)
    assert identity(owner).refresh_token_encrypted == before.refresh_token_encrypted
  end

  test "switching the method off returns its owners to the platform sender", %{owner: owner} do
    sender = sender(owner)
    resource = %{organizer_user_id: owner.id}

    assert {:ok, %Sender{kind: :custom_sender, method: :microsoft}} =
             EmailSending.resolve_booking_sender(resource)

    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)

    assert {:ok, %Sender{kind: :platform}} = EmailSending.resolve_booking_sender(resource)
    assert {:error, :method_unavailable} = EmailSending.delivery_credentials(sender)
    assert identity(owner).enabled
  end

  test "an instance without a Microsoft app does not offer the method", %{owner: owner} do
    sender(owner)
    with_scoped_config(:tymeslot, outlook_oauth: [state_secret: "state-secret"])
    with_scoped_system_env(%{"OUTLOOK_CLIENT_ID" => nil, "OUTLOOK_CLIENT_SECRET" => nil})

    assert {:ok, %Sender{kind: :platform}} =
             EmailSending.resolve_booking_sender(%{organizer_user_id: owner.id})
  end

  # An email job stops after its budget and is then discarded, so the budget has
  # to hold the longest wait for another refresh and the request after it.
  test "the send budget covers a token refresh" do
    assert Delivery.send_budget_ms() >= Delivery.send_deadline_ms() + 5_000 + 8_000
    assert Refresh.lock_key(:email_sending, 1) != Refresh.lock_key(:calendar, 1)
  end

  defp sender(owner, overrides \\ []),
    do: owner |> saved_microsoft_identity(overrides) |> Sender.from_settings()

  defp expire_token_at(sender, expires_at) do
    Repo.update_all(from(s in SendingIdentitySchema, where: s.id == ^sender.settings_id),
      set: [token_expires_at: expires_at]
    )
  end

  defp identity(owner), do: Repo.get_by!(SendingIdentitySchema, user_id: owner.id)

  defp status(owner), do: identity(owner).last_error || :healthy

  defp accept(conn), do: Conn.send_resp(conn, 202, "")

  defp refuse(conn, status, body),
    do: conn |> Conn.put_status(status) |> ReqTest.json(body)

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
