defmodule Tymeslot.Workers.SyncExchangeDelegatedMailboxTest do
  @moduledoc """
  The verdict and the stored `sync_error` of an Exchange sync whose read of
  another person's mailbox (one the owner added and set to block) fails:
  a refusal of the login, a mailbox the server does not have, any other
  code the server answers for it, and a server error.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs
  import Tymeslot.Factory

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  @base_url "https://delegated.example.com/EWS/Exchange.asmx"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    ExchangeCase.reset_breaker(@base_url)
    :ok
  end

  describe "another person's mailbox failing" do
    setup do
      integration =
        insert(:calendar_integration,
          provider: "exchange",
          base_url: @base_url,
          username_encrypted: Encryption.encrypt("user@example.com"),
          password_encrypted: Encryption.encrypt("secret"),
          provider_account_email: "user@example.com",
          calendar_list: [
            %CalendarEntry{
              id: "alex-cal",
              name: "Calendar",
              owner_address: "alex@example.com",
              selected: true,
              blocks_availability: true
            }
          ]
        )

      %{integration: integration}
    end

    test "discards a refusal of the login, asking the owner to have it shared", %{
      integration: integration
    } do
      stub_alex_refused("ErrorNoFreeBusyAccess")

      assert {:discard, reason} = run(integration)
      assert SyncExchangeCalendarWorker.expected_outcome?(reason)

      assert Repo.reload!(integration).sync_error ==
               "Tymeslot could not read the busy times of a mailbox you added: ask its owner to share their calendar with you, or remove it."
    end

    test "discards a mailbox the server does not have, saying so", %{integration: integration} do
      stub_alex_refused("ErrorMailRecipientNotFound")

      assert {:discard, reason} = run(integration)
      assert SyncExchangeCalendarWorker.expected_outcome?(reason)

      assert Repo.reload!(integration).sync_error ==
               "A mailbox you added does not exist on this server."
    end

    test "retries any other code the server answers for it", %{integration: integration} do
      stub_alex_refused("ErrorProxyRequestProcessingFailed")

      assert {:error,
              {:delegated_mailbox_unreachable, "alex@example.com",
               "ErrorProxyRequestProcessingFailed"}} = run(integration)

      assert Repo.reload!(integration).sync_error ==
               "Tymeslot could not complete the request against the calendar server."
    end

    test "discards a server error as one on the login's own mailbox", %{integration: integration} do
      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        if body =~ "alex@example.com" do
          Conn.resp(conn, 503, "Service Unavailable")
        else
          conn
          |> Conn.put_resp_content_type("text/xml")
          |> Conn.resp(200, availability_response(body, [default_interval()]))
        end
      end)

      assert {:discard, reason} = run(integration)
      assert reason =~ "server error"
      assert Repo.reload!(integration).sync_error =~ "Tymeslot will retry automatically"
    end
  end

  defp stub_alex_refused(code) do
    stub_full_sync(
      intervals: %{
        "user@example.com" => [default_interval()],
        "alex@example.com" => {:refused, code}
      }
    )
  end
end
