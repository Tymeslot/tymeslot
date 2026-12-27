defmodule Tymeslot.Test.CalDAVAccountStub do
  @moduledoc """
  Plays a CalDAV account behind `Tymeslot.HTTPClientMock.request/5`, for the
  search of every calendar of an account for one event
  (`CaldavCommon.find_moved_event/2`): calendar discovery's PROPFIND, and the
  calendar-query REPORT by UID each calendar is asked.

  `answer/4` is meant for a test's own `request/5` stub, so that the test
  keeps answering its other requests (a Talk server's DELETE, say):

      stub(HTTPClientMock, :request, fn
        :delete, url, _body, _headers, _opts -> ...
        method, url, body, _headers, _opts -> CalDAVAccountStub.answer(account, method, url, body)
      end)

  The account is a map:

    * `:calendars`: the collection paths discovery finds.
    * `:read_only`: those of them discovery reports the account can only
      read, by a `current-user-privilege-set` without write.
    * `:resources`: `%{path => [{href, ical}]}`, the event resources each
      calendar holds, each as a third element with its ETag where that matters.
    * `:failing`: statuses by path, for a REPORT, or for discovery
      (`:discovery`), that the server fails with. `{:owner, path}` fails the
      question whose calendar the one at `path` is.
    * `:owners`: by path, the principal the server names as a calendar's
      `DAV:owner`, or nil where it names none. The account's own by default.
    * `:shared`: the paths of the calendars somebody shares with the account.
    * `:notify`: a pid told `{:dav_report, path, uid}` of every REPORT.
    * `:on_report`: a function of no arguments, called at every REPORT.

  A REPORT matches the UID as a real server's `text-match` does, as a
  substring, so that the caller's own exact match is what is tested.

  `serve/2` plays the same account to a whole sync, as a `Req.Test` plug. It
  reads two more keys:

    * `:tokens`: by path, the sync token or CTag the collection has now.
    * `:deltas`: `%{path => %{changed: [{href, ical}], deleted: [href]}}`,
      what a sync-collection REPORT answers. A path with none has an empty
      delta.

  `:failing` fails only the search for one event there, not the sync's own
  reads.
  """

  alias Plug.Conn

  @doc """
  An account that holds no event, for the tests of a booking whose event its
  CalDAV calendar reports missing: nor is it in any other calendar.
  """
  @spec stub_without_events(term()) :: :ok
  def stub_without_events(_context \\ nil) do
    Mox.stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      answer(%{calendars: ["/calendars/host/work/"]}, method, url, body)
    end)

    :ok
  end

  @spec answer(map(), atom(), String.t(), String.t()) :: {:ok, Req.Response.t()}
  def answer(account, :propfind, url, body) do
    if body =~ "owner",
      do: ownership(account, URI.parse(url).path),
      else: discovery(account)
  end

  def answer(account, :report, url, body) do
    path = URI.parse(url).path

    case Regex.run(~r{<c:text-match[^>]*>([^<]*)</c:text-match>}, body) do
      [_match, uid] -> search(account, path, uid)
      nil -> account |> resources(path) |> Enum.map(&event_response/1) |> multistatus()
    end
  end

  @principal "/principals/host/"

  defp ownership(account, path) do
    case get_in(account, [:failing, {:owner, path}]) do
      nil ->
        owner = account |> Map.get(:owners, %{}) |> Map.get(path, @principal)
        multistatus([ownership_response(path, owner, path in Map.get(account, :shared, []))])

      status ->
        {:ok, %Req.Response{status: status, body: ""}}
    end
  end

  defp ownership_response(path, owner, shared?),
    do: """
    <D:response>
      <D:href>#{path}</D:href>
      <D:propstat>
        <D:prop>
          <D:owner>#{if owner, do: "<D:href>#{owner}</D:href>"}</D:owner>
          <D:current-user-principal><D:href>#{@principal}</D:href></D:current-user-principal>
          <D:resourcetype>
            <D:collection/><C:calendar/>
            #{if shared?, do: ~s(<CS:shared xmlns:CS="http://calendarserver.org/ns/"/>)}
          </D:resourcetype>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    """

  defp discovery(account) do
    case get_in(account, [:failing, :discovery]) do
      nil ->
        read_only = Map.get(account, :read_only, [])

        account
        |> Map.get(:calendars, [])
        |> Enum.map(&calendar_response(&1, &1 in read_only))
        |> multistatus()

      status ->
        {:ok, %Req.Response{status: status, body: ""}}
    end
  end

  defp search(account, path, uid) do
    if pid = account[:notify], do: send(pid, {:dav_report, path, uid})
    if on_report = account[:on_report], do: on_report.()

    case get_in(account, [:failing, path]) do
      nil ->
        account
        |> resources(path)
        |> Enum.filter(&(elem(&1, 1) =~ "UID:" <> uid))
        |> Enum.map(&event_response/1)
        |> multistatus()

      status ->
        {:ok, %Req.Response{status: status, body: ""}}
    end
  end

  @doc "Answers one request of a sync, and of the search it makes, from `account`."
  @spec serve(Conn.t(), map()) :: Conn.t()
  def serve(conn, account) do
    {:ok, body, conn} = Conn.read_body(conn)
    path = conn.request_path

    {:ok, response} =
      cond do
        body =~ "sync-collection" ->
          delta(account, path)

        body =~ "text-match" ->
          answer(account, :report, path, body)

        conn.method == "REPORT" ->
          account |> resources(path) |> Enum.map(&event_response/1) |> multistatus()

        body =~ "getctag" or body =~ "sync-token" ->
          multistatus([token_response(account, path)])

        true ->
          answer(account, :propfind, path, body)
      end

    conn
    |> Conn.put_resp_header("content-type", "application/xml")
    |> Conn.send_resp(response.status, response.body)
  end

  defp resources(account, path), do: account |> Map.get(:resources, %{}) |> Map.get(path, [])

  defp delta(account, path) do
    %{changed: changed, deleted: deleted} =
      Map.merge(%{changed: [], deleted: []}, get_in(account, [:deltas, path]) || %{})

    multistatus(
      Enum.map(changed, &event_response/1) ++
        Enum.map(deleted, &deleted_response/1) ++
        ["<D:sync-token>#{account.tokens[path]}</D:sync-token>"]
    )
  end

  defp deleted_response(href),
    do: """
    <D:response>
      <D:href>#{href}</D:href>
      <D:status>HTTP/1.1 404 Not Found</D:status>
    </D:response>
    """

  defp token_response(account, path),
    do: """
    <D:response>
      <D:href>#{path}</D:href>
      <D:propstat>
        <D:prop>
          <D:sync-token>#{account.tokens[path]}</D:sync-token>
          <CS:getctag xmlns:CS="http://calendarserver.org/ns/">#{account.tokens[path]}</CS:getctag>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    """

  defp multistatus(responses),
    do:
      {:ok,
       %Req.Response{
         status: 207,
         body: """
         <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
         #{Enum.join(responses)}
         </D:multistatus>
         """
       }}

  defp calendar_response(path, read_only?),
    do: """
    <D:response>
      <D:href>#{path}</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>#{path}</D:displayname>
          <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
          #{if read_only?, do: read_privileges()}
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    """

  defp event_response({href, ical}), do: event_response({href, ical, ~s("etag-1")})

  defp event_response({href, ical, etag}),
    do: """
    <D:response>
      <D:href>#{href}</D:href>
      <D:propstat>
        <D:prop>
          <D:getetag>#{etag}</D:getetag>
          <C:calendar-data><![CDATA[#{ical}]]></C:calendar-data>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    """

  defp read_privileges,
    do: """
    <D:current-user-privilege-set>
      <D:privilege><D:read/></D:privilege>
      <D:privilege><C:read-free-busy/></D:privilege>
    </D:current-user-privilege-set>
    """
end
