defmodule Tymeslot.Integrations.Calendar.ReconnectionDelegatedCalendarsTest do
  @moduledoc """
  Reconnecting a CalDAV connection keeps a calendar another person delegated
  to it, with the owner's choices, while the server cannot say it is gone.
  Discovery runs over the real HTTP client against a stub server whose
  delegator does not answer.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  import Tymeslot.CalDAVTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Security.Encryption

  @base_url "http://localhost:65432"
  @bob "/remote.php/dav/principals/users/bob/"
  @bob_home "/remote.php/dav/calendars/bob/"
  @alice "/remote.php/dav/principals/users/alice/"
  @alice_calendar "/remote.php/dav/calendars/alice/personal/"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {ReqTest, :tymeslot_http})
    with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)
    CalendarCircuitBreaker.reset(:caldav)
    CalendarCircuitBreaker.reset(:caldav, ProviderBreakers.host_from_base_url(@base_url))
    :ok
  end

  # Bob's own calendar and his delegations answer; Alice, who delegated hers
  # to him, does not.
  defp serve_with_silent_delegator do
    routes = %{
      {:principal, "/"} => principal_xml(@bob),
      {:principal_props, @bob} => calendar_home_set_xml(@bob_home),
      {:listing, @bob_home} =>
        calendar_listing_xml(@bob_home, [
          {@bob_home <> "personal/", "Personal", ["read", "write"]}
        ]),
      {:proxy, @bob} => proxy_for_xml([@alice], []),
      {:principal_props, @alice} => 503
    }

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      case Map.get(routes, {request_kind(body), conn.request_path}, 404) do
        status when is_integer(status) ->
          Conn.send_resp(conn, status, "")

        xml ->
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, xml)
      end
    end)
  end

  defp request_kind(body) do
    cond do
      body =~ "current-user-principal" -> :principal
      body =~ "calendar-proxy-write-for" -> :proxy
      body =~ "calendar-home-set" -> :principal_props
      true -> :listing
    end
  end

  test "keeps a delegated calendar whose delegator does not answer, with its choices" do
    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: @base_url,
        username_encrypted: Encryption.encrypt("bob"),
        password_encrypted: Encryption.encrypt("expired"),
        needs_reauth: true,
        calendar_paths: [@bob_home <> "personal/", @alice_calendar],
        calendar_list: [
          %CalendarEntry{
            id: @bob_home <> "personal/",
            path: @bob_home <> "personal/",
            name: "Personal",
            selected: true
          },
          %CalendarEntry{
            id: @alice_calendar,
            path: @alice_calendar,
            name: "Personal",
            selected: true,
            blocks_availability: false,
            owner_name: "Alice",
            owner_principal: @alice
          }
        ]
      )

    serve_with_silent_delegator()

    assert {:ok, :needs_calendar_selection, payload} =
             Reconnection.reconnect(integration, %{
               "url" => @base_url,
               "username" => "bob",
               "password" => "renewed"
             })

    assert @alice_calendar in Enum.map(payload.calendars, &CalendarEntry.normalize(&1).path)

    assert {:ok, updated} =
             Reconnection.finalise_account_change(
               integration,
               payload,
               Reconnection.selected_paths(integration)
             )

    assert %CalendarEntry{selected: true, blocks_availability: false} =
             Enum.find(updated.calendar_list, &(&1.path == @alice_calendar))
  end
end
