defmodule Tymeslot.Integrations.Calendar.Exchange.DelegatedMailboxDiscoveryTest do
  @moduledoc """
  Covers discovering the calendars of other people's mailboxes an Exchange
  login can open, alongside the login's own.

  Each stub answers by the operation a request names rather than by its
  position, so the own-mailbox `FindFolder` and every delegated `GetFolder` get
  their own answer however many mailboxes a test lists.
  """

  use Tymeslot.ExchangeCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Security.Encryption

  describe "discover_calendars/1 with delegated mailboxes" do
    test "lists the delegated mailboxes' calendars after the login's own, in list order" do
      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar"),
        "jo@example.com" => ExchangeFixtures.get_folder_response("jo-cal", "Kalender", false)
      })

      assert {:ok, entries} =
               Provider.discover_calendars(
                 config(delegated_mailboxes: ["alex@example.com", "jo@example.com"])
               )

      assert Enum.map(entries, &{&1.id, &1.owner_address, &1.read_only, &1.primary}) == [
               {"cal-1", nil, false, true},
               {"alex-cal", "alex@example.com", false, false},
               {"jo-cal", "jo@example.com", true, false}
             ]
    end

    test "discovers a persisted integration's delegated mailboxes" do
      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")
      })

      integration = %CalendarIntegrationSchema{
        id: 1,
        provider: "exchange",
        base_url: "https://mail.example.com/EWS/Exchange.asmx",
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        delegated_mailboxes: ["alex@example.com"]
      }

      assert {:ok, [%{id: "cal-1"}, %{id: "alex-cal", owner_address: "alex@example.com"}]} =
               Provider.discover_calendars_for_integration(integration)
    end

    test "lists a calendar once when a listed mailbox is the login's own" do
      stub_discovery(%{
        "user@example.com" => ExchangeFixtures.get_folder_response("cal-1", "Calendar")
      })

      assert {:ok, [%{id: "cal-1", owner_address: nil}]} =
               Provider.discover_calendars(config(delegated_mailboxes: ["user@example.com"]))
    end

    test "fails naming a delegated mailbox the login may not open" do
      # Answering with the other calendars would be persisted as the refused
      # mailbox's calendars having gone.
      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar"),
        "jo@example.com" => ExchangeFixtures.failed_response("GetFolder", "ErrorAccessDenied")
      })

      assert Provider.discover_calendars(
               config(delegated_mailboxes: ["alex@example.com", "jo@example.com"])
             ) == {:error, {:delegated_mailbox_unreachable, "jo@example.com", :permission}}
    end

    test "fails naming a delegated mailbox the server does not have" do
      for code <- ["ErrorNonExistentMailbox", "ErrorFolderNotFound"] do
        stub_discovery(%{
          "jo@example.com" => ExchangeFixtures.failed_response("GetFolder", code)
        })

        assert Provider.discover_calendars(config(delegated_mailboxes: ["jo@example.com"])) ==
                 {:error, {:delegated_mailbox_unreachable, "jo@example.com", :not_found}}
      end
    end

    test "fails with the server's own code for any other refusal" do
      stub_discovery(%{
        "jo@example.com" =>
          ExchangeFixtures.failed_response("GetFolder", "ErrorInternalServerError")
      })

      assert Provider.discover_calendars(config(delegated_mailboxes: ["jo@example.com"])) ==
               {:error,
                {:delegated_mailbox_unreachable, "jo@example.com", "ErrorInternalServerError"}}
    end
  end

  describe "discover_calendars/1 naming a delegated mailbox's owner" do
    test "names the calendar after the person the directory resolves the address to" do
      stub_discovery(
        %{"alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")},
        %{"alex@example.com" => resolved([{"Alex Example", "alex@example.com"}])}
      )

      assert {:ok, [_own, alex]} =
               Provider.discover_calendars(config(delegated_mailboxes: ["alex@example.com"]))

      assert {alex.owner_name, alex.owner_address} == {"Alex Example", "alex@example.com"}
      assert DisplayHelpers.extract_calendar_display_name(alex) == "Calendar (Alex Example)"
    end

    test "takes the candidate at exactly the address among several" do
      stub_discovery(
        %{"alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")},
        %{
          "alex@example.com" =>
            resolved([
              {"Alexandra Other", "alexandra@example.com"},
              {"Alex Example", "Alex@Example.com"}
            ])
        }
      )

      assert {:ok, [_own, %{owner_name: "Alex Example"}]} =
               Provider.discover_calendars(config(delegated_mailboxes: ["alex@example.com"]))
    end

    test "keeps the address when no candidate is at exactly that address" do
      # Naming the calendar after any candidate would name the wrong person,
      # however many of them there are.
      for candidates <- [
            [{"Alex Elsewhere", "alex@example.org"}],
            [
              {"Alexandra Other", "alexandra@example.com"},
              {"Alex Elsewhere", "alex@example.org"}
            ],
            [
              {"Alexandra Other", "alexandra@example.com"},
              {"Alexandra Other", "alex.other@example.com"}
            ]
          ] do
        stub_discovery(
          %{"alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")},
          %{"alex@example.com" => resolved(candidates)}
        )

        assert {:ok, [_own, alex]} =
                 Provider.discover_calendars(config(delegated_mailboxes: ["alex@example.com"]))

        assert alex.owner_name == nil

        assert DisplayHelpers.extract_calendar_display_name(alex) ==
                 "Calendar (alex@example.com)"
      end
    end

    test "keeps the address when the directory knows nobody there" do
      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")
      })

      assert {:ok, [_own, %{owner_name: nil, owner_address: "alex@example.com"}]} =
               Provider.discover_calendars(config(delegated_mailboxes: ["alex@example.com"]))
    end

    test "keeps the address, and still discovers, when the server faults the lookup" do
      stub_discovery(
        %{"alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")},
        %{"alex@example.com" => fault_envelope("The request is invalid.")}
      )

      assert {:ok, [_own, %{id: "alex-cal", owner_name: nil}]} =
               Provider.discover_calendars(config(delegated_mailboxes: ["alex@example.com"]))
    end

    # A failed request counts towards the host's circuit breaker, so one
    # lookup per mailbox against a server refusing them all would open it.
    test "stops looking names up once a lookup fails, and still discovers every calendar" do
      test_pid = self()

      delegated = %{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar"),
        "jo@example.com" => ExchangeFixtures.get_folder_response("jo-cal", "Calendar"),
        "sam@example.com" => ExchangeFixtures.get_folder_response("sam-cal", "Calendar")
      }

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        if body =~ "<m:ResolveNames" do
          send(test_pid, :name_lookup)
          Conn.resp(conn, 503, "Service Unavailable")
        else
          response =
            ExchangeFixtures.discovery_response(
              body,
              ExchangeFixtures.find_folder_response(),
              delegated
            )

          conn
          |> Conn.put_resp_content_type("text/xml")
          |> Conn.resp(200, response)
        end
      end)

      assert {:ok, entries} =
               Provider.discover_calendars(
                 config(
                   delegated_mailboxes: ["alex@example.com", "jo@example.com", "sam@example.com"]
                 )
               )

      assert Enum.map(entries, &{&1.id, &1.owner_name}) == [
               {"cal-1", nil},
               {"alex-cal", nil},
               {"jo-cal", nil},
               {"sam-cal", nil}
             ]

      assert_received :name_lookup
      refute_received :name_lookup
    end
  end

  defp resolved(candidates), do: ExchangeFixtures.resolve_names_response(candidates)

  defp stub_discovery(delegated, names \\ %{}) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      response =
        ExchangeFixtures.discovery_response(
          body,
          ExchangeFixtures.find_folder_response(),
          delegated,
          names
        )

      conn
      |> Conn.put_resp_content_type("text/xml")
      |> Conn.resp(200, response)
    end)
  end
end
