defmodule Tymeslot.CalDAVTestHelpers do
  @moduledoc """
  Shared test helpers for CalDAV-based calendar providers.

  Provides common assertions for CalDAV, Nextcloud, and Radicale providers, and
  builders for the PROPFIND responses the RFC 4791 discovery chain walks.
  """

  import ExUnit.Assertions

  alias Plug.Conn

  @doc """
  Asserts that a schema has the required CalDAV base fields.
  """
  @spec assert_has_caldav_base_fields(map()) :: :ok
  def assert_has_caldav_base_fields(schema) do
    assert schema[:base_url][:type] == :string
    assert schema[:base_url][:required] == true
    assert schema[:username][:type] == :string
    assert schema[:username][:required] == true
    assert schema[:password][:type] == :string
    assert schema[:password][:required] == true

    :ok
  end

  @doc """
  A `current-user-principal` PROPFIND response pointing at `href`.
  """
  @spec principal_xml(String.t()) :: String.t()
  def principal_xml(href) do
    """
    <D:multistatus xmlns:D="DAV:">
      <D:response>
        <D:propstat>
          <D:prop>
            <D:current-user-principal><D:href>#{href}</D:href></D:current-user-principal>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  @doc """
  A `calendar-home-set` PROPFIND response pointing at `href`.
  """
  @spec calendar_home_set_xml(String.t()) :: String.t()
  def calendar_home_set_xml(href) do
    """
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:response>
        <D:propstat>
          <D:prop>
            <C:calendar-home-set><D:href>#{href}</D:href></C:calendar-home-set>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  @doc """
  A principal's `calendar-user-address-set` PROPFIND response, the first of
  `addresses` marked preferred, the way Open-Xchange answers.
  """
  @spec calendar_user_address_set_xml([String.t()]) :: String.t()
  def calendar_user_address_set_xml(addresses) do
    hrefs =
      addresses
      |> Enum.with_index()
      |> Enum.map_join(fn
        {address, 0} -> ~s(<D:href preferred="1">mailto:#{address}</D:href>)
        {address, _index} -> "<D:href>mailto:#{address}</D:href>"
      end)

    """
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:response>
        <D:href>/principals/users/3</D:href>
        <D:propstat>
          <D:prop>
            <C:calendar-user-address-set>#{hrefs}<D:href>/principals/users/3</D:href></C:calendar-user-address-set>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  @doc """
  A principal's answer to the calendarserver.org proxy PROPFIND, in the shape
  Nextcloud and Baïkal (both sabre/dav) send: the principals that made it
  their write delegate under `calendar-proxy-write-for`, their read delegate
  under `calendar-proxy-read-for`. Zimbra's and iCloud's answers are not
  verified against a live server.
  """
  @spec proxy_for_xml([String.t()], [String.t()]) :: String.t()
  def proxy_for_xml(write_for, read_for) do
    """
    <d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:cs="http://calendarserver.org/ns/">
      <d:response>
        <d:href>/remote.php/dav/principals/users/bob/</d:href>
        <d:propstat>
          <d:prop>
            <cs:calendar-proxy-write-for>#{hrefs(write_for)}</cs:calendar-proxy-write-for>
            <cs:calendar-proxy-read-for>#{hrefs(read_for)}</cs:calendar-proxy-read-for>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  @doc """
  The proxy PROPFIND answered by a server without the calendarserver.org
  proxy extension (Radicale, a plain RFC 4791 server): both properties named
  back in a 404 `propstat`, as RFC 4918 §9.1 has it.
  """
  @spec proxy_for_not_found_xml() :: String.t()
  def proxy_for_not_found_xml do
    """
    <d:multistatus xmlns:d="DAV:">
      <d:response>
        <d:href>/remote.php/dav/principals/users/bob/</d:href>
        <d:propstat>
          <d:prop>
            <x1:calendar-proxy-write-for xmlns:x1="http://calendarserver.org/ns/"/>
            <x1:calendar-proxy-read-for xmlns:x1="http://calendarserver.org/ns/"/>
          </d:prop>
          <d:status>HTTP/1.1 404 Not Found</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  @doc """
  A delegator's principal answering for its display name, calendar home and
  addresses. `name` may be blank and `address` `nil`, the way a principal
  without them answers.
  """
  @spec delegator_principal_xml(String.t(), String.t(), String.t(), String.t() | nil) ::
          String.t()
  def delegator_principal_xml(principal_href, name, home_href, address) do
    address_hrefs = if address, do: "<d:href>mailto:#{address}</d:href>", else: ""

    """
    <d:multistatus xmlns:d="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>#{principal_href}</d:href>
        <d:propstat>
          <d:prop>
            <d:displayname>#{name}</d:displayname>
            <cal:calendar-home-set><d:href>#{home_href}</d:href></cal:calendar-home-set>
            <cal:calendar-user-address-set>#{address_hrefs}<d:href>#{principal_href}</d:href></cal:calendar-user-address-set>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
  end

  @doc """
  A Depth 1 listing of the calendar home at `home_href`: the home itself, then
  one calendar per `{href, display_name, privileges}`, where `privileges` is a
  list of `DAV:` privilege names such as `["read", "write"]`.
  """
  @spec calendar_listing_xml(String.t(), [{String.t(), String.t(), [String.t()]}]) ::
          String.t()
  def calendar_listing_xml(home_href, calendars) do
    responses =
      Enum.map_join(calendars, fn {href, name, privileges} ->
        """
        <d:response>
          <d:href>#{href}</d:href>
          <d:propstat>
            <d:prop>
              <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype>
              <d:displayname>#{name}</d:displayname>
              <d:current-user-privilege-set>#{Enum.map_join(privileges, &"<d:privilege><d:#{&1}/></d:privilege>")}</d:current-user-privilege-set>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        """
      end)

    """
    <d:multistatus xmlns:d="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav">
      <d:response>
        <d:href>#{home_href}</d:href>
        <d:propstat>
          <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
      #{responses}
    </d:multistatus>
    """
  end

  @doc """
  Answers the two PROPFINDs `CalDAV.Discovery.calendar_user_addresses/1`
  sends, as an Open-Xchange account owning `addresses` would, for a
  `Req.Test` stub that still answers the test's other requests itself:

      ReqTest.stub(:tymeslot_http, fn
        %{method: "PROPFIND"} = conn -> CalDAVTestHelpers.answer_address_lookup(conn, addresses)
        conn -> ...
      end)
  """
  @spec answer_address_lookup(Conn.t(), [String.t()]) :: Conn.t()
  def answer_address_lookup(conn, addresses) do
    {:ok, body, conn} = Conn.read_body(conn)

    xml =
      if body =~ "calendar-user-address-set",
        do: calendar_user_address_set_xml(addresses),
        else: principal_xml("/principals/users/3")

    Conn.send_resp(conn, 207, xml)
  end

  defp hrefs(hrefs), do: Enum.map_join(hrefs, &"<d:href>#{&1}</d:href>")
end
