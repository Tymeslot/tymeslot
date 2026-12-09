defmodule Tymeslot.Integrations.Calendar.Exchange.DiscoveryTest do
  @moduledoc """
  Covers discovering an Exchange mailbox's folders through the shared
  discovery funnel the connection form calls.

  Two things here are Exchange's alone and fail silently if they regress. The
  funnel drops any calendar the sync could not later address, and it decides
  that on `path` — which an EWS folder does not have, since it is named by the
  opaque `FolderId` the server issues. `CalendarEntry.with_defaults/1` copies
  that id across, and if it stopped doing so the funnel would answer
  `{:ok, []}` and the form would render a mailbox holding no calendars. And
  `verify_ssl` has to reach the transport, because discovery runs before the
  integration whose column would otherwise carry it exists.
  """

  # async: false so `Mox.set_mox_from_context/1` puts the mock in global mode:
  # the discovery chain runs its HTTP call inside a circuit-breaker process,
  # which holds no Mox allowance of its own.
  use Tymeslot.DataCase, async: false

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Discovery
  alias Tymeslot.Integrations.Calendar.Orchestration.Workflows
  alias Tymeslot.Integrations.Calendar.Shared.DiscoveryCache

  @moduletag :integrations
  @moduletag :calendar
  @moduletag sync: :global_state

  setup :verify_on_exit!

  setup do
    DiscoveryCache.clear_all()
    :ok
  end

  @folder_id "AAAAAHWP+wXiGGhNkiDQ+d65ZYgBAAEAAAA="

  @find_folder_response """
  <?xml version="1.0" encoding="utf-8"?>
  <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"
              xmlns:t="http://schemas.microsoft.com/exchange/services/2006/types"
              xmlns:m="http://schemas.microsoft.com/exchange/services/2006/messages">
    <s:Body>
      <m:FindFolderResponse>
        <m:ResponseMessages>
          <m:FindFolderResponseMessage ResponseClass="Success">
            <m:ResponseCode>NoError</m:ResponseCode>
            <m:RootFolder>
              <t:Folders>
                <t:CalendarFolder>
                  <t:FolderId Id="#{@folder_id}" ChangeKey="ck1"/>
                  <t:DisplayName>Calendar</t:DisplayName>
                </t:CalendarFolder>
              </t:Folders>
            </m:RootFolder>
          </m:FindFolderResponseMessage>
        </m:ResponseMessages>
      </m:FindFolderResponse>
    </s:Body>
  </s:Envelope>
  """

  defp discover(user, opts) do
    Calendar.discover_and_filter_calendars(
      :exchange,
      "https://mail.example.com/EWS/Exchange.asmx",
      "alice@example.com",
      "secret",
      user.id,
      opts
    )
  end

  describe "discover_and_filter_calendars/6 for Exchange" do
    setup do
      user = insert(:user)
      insert(:profile, user: user)
      %{user: user}
    end

    test "keeps a folder the funnel can still address", %{user: user} do
      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: @find_folder_response}}
      end)

      assert {:ok, %{calendars: calendars}} = discover(user, [])

      # The whole point: a folder that survives the funnel's `path` filter,
      # which it only does because `with_defaults/1` carries the FolderId over.
      # Were it dropped, the form would say "no calendars were discovered".
      assert [folder] = calendars
      assert folder.id == @folder_id
      assert folder.name == "Calendar"
      assert folder.path == @folder_id
    end

    test "passes verify_ssl false through to the transport", %{user: user} do
      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, opts ->
        send(test_pid, {:transport_opts, opts})
        {:ok, %Req.Response{status: 200, body: @find_folder_response}}
      end)

      assert {:ok, _result} = discover(user, verify_ssl: false)

      assert_received {:transport_opts, opts}

      # An on-premises server behind a self-signed certificate is refused
      # outright if the setting does not reach the connect options here.
      connect_options = Keyword.get(opts, :connect_options, [])
      transport_opts = Keyword.get(connect_options, :transport_opts, [])
      assert Keyword.get(transport_opts, :verify) == :verify_none
    end

    test "verifies the certificate when the caller says nothing", %{user: user} do
      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, opts ->
        send(test_pid, {:transport_opts, opts})
        {:ok, %Req.Response{status: 200, body: @find_folder_response}}
      end)

      assert {:ok, _result} = discover(user, [])

      assert_received {:transport_opts, opts}

      connect_options = Keyword.get(opts, :connect_options, [])
      transport_opts = Keyword.get(connect_options, :transport_opts, [])
      refute Keyword.get(transport_opts, :verify) == :verify_none
    end
  end

  describe "discovering the mailboxes delegated to an Exchange login" do
    setup do
      %{user: insert(:user)}
    end

    test "lists each listed mailbox's calendar, owned by that mailbox", %{user: user} do
      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar"),
        "jo@example.com" => ExchangeFixtures.get_folder_response("jo-cal", "Calendar", false)
      })

      assert {:ok, %{calendars: calendars}} =
               discover(user, delegated_mailboxes: ["alex@example.com", "jo@example.com"])

      assert Enum.map(calendars, &{&1.id, &1.owner_address, &1.read_only}) == [
               {@folder_id, nil, false},
               {"alex-cal", "alex@example.com", false},
               {"jo-cal", "jo@example.com", true}
             ]
    end

    test "names a mailbox the login may not open", %{user: user} do
      stub_discovery(%{
        "jo@example.com" => ExchangeFixtures.failed_response("GetFolder", "ErrorAccessDenied")
      })

      # Its own category, so the connection form shows it on the list of
      # mailboxes rather than above the whole form.
      assert {:error, {:delegated_mailbox, message}} =
               discover(user, delegated_mailboxes: ["jo@example.com"])

      assert message ==
               "Tymeslot could not open the calendar of jo@example.com: ask its owner to share it with you, or remove it."
    end

    test "names a mailbox the server does not have", %{user: user} do
      stub_discovery(%{
        "jo@example.com" =>
          ExchangeFixtures.failed_response("GetFolder", "ErrorNonExistentMailbox")
      })

      assert {:error, {:delegated_mailbox, "There is no mailbox jo@example.com on this server."}} =
               discover(user, delegated_mailboxes: ["jo@example.com"])
    end

    test "falls back to the generic message for any other refusal", %{user: user} do
      stub_discovery(%{
        "jo@example.com" =>
          ExchangeFixtures.failed_response("GetFolder", "ErrorInternalServerError")
      })

      assert {:error, {:unknown, message}} =
               discover(user, delegated_mailboxes: ["jo@example.com"])

      assert message =~ "An unexpected error occurred with"
      refute message =~ "jo@example.com"
    end

    # A server error says nothing about the mailbox, so it is not pinned on
    # Jo: the owner is told what the same failure of their own mailbox says.
    test "words a server error opening a mailbox as it would for the login's own", %{
      user: user
    } do
      stub_server_error(fn body -> body =~ "<m:GetFolder>" end)
      assert {:error, delegated} = discover(user, delegated_mailboxes: ["jo@example.com"])

      stub_server_error(fn _body -> true end)
      assert {:error, own} = discover(user, delegated_mailboxes: [])

      assert delegated == own
      refute elem(delegated, 1) =~ "jo@example.com"
    end

    test "a failed refresh leaves the stored calendars as they were", %{user: user} do
      # Jo's calendar was selected while the mailbox was shared. A refresh
      # that cannot open it any more must not read as Jo's calendar having
      # gone, or the selection, and with it the bookings into it, are lost.
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx",
          delegated_mailboxes: ["jo@example.com"],
          calendar_list: [
            %{"id" => @folder_id, "path" => @folder_id, "name" => "Calendar", "selected" => true},
            %{
              "id" => "jo-cal",
              "path" => "jo-cal",
              "name" => "Calendar",
              "selected" => true,
              "owner_address" => "jo@example.com"
            }
          ]
        )

      stored = Repo.get!(CalendarIntegrationSchema, integration.id).calendar_list

      stub_discovery(%{
        "jo@example.com" => ExchangeFixtures.failed_response("GetFolder", "ErrorAccessDenied")
      })

      assert {:error, message} = Workflows.update_integration_with_discovery(integration)
      assert message =~ "jo@example.com"

      assert Repo.get!(CalendarIntegrationSchema, integration.id).calendar_list == stored
    end
  end

  describe "rediscovering a saved Exchange account" do
    test "is metered like any other server the user names" do
      user = insert(:user)

      exchange =
        insert(:calendar_integration,
          user: user,
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx"
        )

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: @find_folder_response}}
      end)

      results = for _n <- 1..31, do: Discovery.discover_calendars_for_integration(exchange)

      assert {:ok, [%{id: @folder_id}]} = hd(results)
      assert {:error, {:rate_limited, _message}} = List.last(results)
    end
  end

  defp stub_server_error(fails?) do
    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
      if fails?.(body),
        do: {:ok, %Req.Response{status: 503, body: "Service Unavailable"}},
        else: {:ok, %Req.Response{status: 200, body: @find_folder_response}}
    end)
  end

  defp stub_discovery(delegated) do
    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
      {:ok,
       %Req.Response{
         status: 200,
         body: ExchangeFixtures.discovery_response(body, @find_folder_response, delegated)
       }}
    end)
  end
end
