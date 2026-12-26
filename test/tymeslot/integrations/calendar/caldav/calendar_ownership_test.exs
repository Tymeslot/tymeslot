defmodule Tymeslot.Integrations.Calendar.CalDAV.CalendarOwnershipTest do
  use ExUnit.Case, async: true

  @moduletag :calendar

  import Mox

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarOwnership

  setup :verify_on_exit!

  @path "/calendars/host/new/"
  @client %{base_url: "https://dav.example.com/dav", username: "host", password: "secret"}

  test "a calendar the server says the account owns is its own" do
    assert ask(owner: "/principals/host/", account: "/principals/host/") == :own
  end

  test "however the server spells the principal" do
    assert ask(owner: "https://dav.example.com/principals/h%40x", account: "/principals/h@x/") ==
             :own
  end

  test "one the account shares with others is its own" do
    assert ask(
             owner: "/principals/host/",
             account: "/principals/host/",
             extra:
               "<d:resourcetype><cs:shared-owner/></d:resourcetype>" <>
                 "<d:share-access><d:shared-owner/></d:share-access>"
           ) == :own
  end

  for {name, answer} <- [
        {"belongs to somebody else", [owner: "/principals/grace/", account: "/principals/host/"]},
        {"has no owner told", [account: "/principals/host/"]},
        {"has an owner, and an account that is not told", [owner: "/principals/host/"]},
        {"is shared with the account",
         [
           owner: "/principals/host/",
           account: "/principals/host/",
           extra: "<d:resourcetype><cs:shared/></d:resourcetype>"
         ]},
        {"is open to the account by its share access",
         [
           owner: "/principals/host/",
           account: "/principals/host/",
           extra: "<d:share-access><d:read-write/></d:share-access>"
         ]}
      ] do
    test "a calendar that #{name} is not proven to be" do
      assert ask(unquote(answer)) == :unproven
    end
  end

  test "an answer that is no XML proves nothing" do
    answer({:ok, %Req.Response{status: 207, body: "<html><p>Welcome"}})
    assert CalendarOwnership.ask(@client, @path) == :unproven
  end

  test "a server that fails is an error" do
    answer({:ok, %Req.Response{status: 503, body: ""}})
    assert {:error, _reason} = CalendarOwnership.ask(@client, @path)
  end

  defp ask(props) do
    body = """
    <?xml version="1.0"?>
    <d:multistatus xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/">
      <d:response>
        <d:href>#{@path}</d:href>
        <d:propstat>
          <d:prop>
            <d:owner>#{href(props[:owner])}</d:owner>
            <d:current-user-principal>#{href(props[:account])}</d:current-user-principal>
            #{props[:extra]}
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """

    answer({:ok, %Req.Response{status: 207, body: body}})
    CalendarOwnership.ask(@client, @path)
  end

  defp href(nil), do: ""
  defp href(principal), do: "<d:href>#{principal}</d:href>"

  # Asked of the calendar itself, and of nothing below it.
  defp answer(response) do
    expect(HTTPClientMock, :request, fn :propfind, url, body, headers, _opts ->
      assert url == "https://dav.example.com" <> @path
      assert {"Depth", "0"} in headers
      assert body =~ "owner"
      response
    end)
  end
end
