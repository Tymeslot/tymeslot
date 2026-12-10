defmodule Tymeslot.Integrations.Calendar.CalDAV.XmlHandlerProxyTest do
  @moduledoc """
  Reading which principals delegated their calendars to the connected
  account, through the calendarserver.org proxy extension.
  """
  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :calendar

  import Tymeslot.CalDAVTestHelpers

  alias Tymeslot.Integrations.Calendar.CalDAV.XmlHandler

  @alice "/remote.php/dav/principals/users/alice/"
  @carol "/remote.php/dav/principals/users/carol/"

  describe "build_propfind_request/1 for the proxy properties" do
    test "asks for both properties in the calendarserver.org namespace" do
      body =
        XmlHandler.build_propfind_request(
          properties: [:calendar_proxy_write_for, :calendar_proxy_read_for]
        )

      assert namespace_of(body, "calendar-proxy-write-for") == "http://calendarserver.org/ns/"
      assert namespace_of(body, "calendar-proxy-read-for") == "http://calendarserver.org/ns/"
    end
  end

  describe "parse_proxy_for/1" do
    test "reads the write-for and read-for principals of a Nextcloud answer" do
      assert XmlHandler.parse_proxy_for(proxy_for_xml([@alice], [@carol])) ==
               {:ok, %{write: [@alice], read: [@carol]}}
    end

    test "reads both lists as empty when the server answers them with a 404 propstat" do
      assert XmlHandler.parse_proxy_for(proxy_for_not_found_xml()) ==
               {:ok, %{write: [], read: []}}
    end

    test "counts a principal in both lists as a write delegator only" do
      assert XmlHandler.parse_proxy_for(proxy_for_xml([@alice], [@alice, @carol])) ==
               {:ok, %{write: [@alice], read: [@carol]}}
    end

    test "lists a principal named twice once" do
      assert XmlHandler.parse_proxy_for(proxy_for_xml([@alice, @alice], [])) ==
               {:ok, %{write: [@alice], read: []}}
    end

    test "returns an error on malformed XML" do
      assert {:error, _reason} = XmlHandler.parse_proxy_for("<<< not xml")
    end
  end

  describe "parse_displayname/1" do
    test "reads a principal's display name" do
      xml = delegator_principal_xml(@alice, " Alice Example ", "/cal/alice/", nil)

      assert XmlHandler.parse_displayname(xml) == {:ok, "Alice Example"}
    end

    test "is not found when the name is blank" do
      xml = delegator_principal_xml(@alice, "  ", "/cal/alice/", nil)

      assert XmlHandler.parse_displayname(xml) == {:error, :not_found}
    end
  end

  # The namespace URI bound to the prefix the request gives `local`.
  defp namespace_of(body, local) do
    [_all, prefix] = Regex.run(~r/<(\w+):#{local}\b/, body)
    [_all, uri] = Regex.run(~r/xmlns:#{prefix}="([^"]+)"/, body)
    uri
  end
end
