defmodule Tymeslot.CalDAVServer do
  @moduledoc """
  A stateful CalDAV server for one test, behind the stubbed HTTP client: it
  stores what is PUT, gives every version an ETag of its own, and holds a
  write to its `If-Match` or `If-None-Match`.

  It stands in for what a canned response cannot: a write that was stored
  although its answer was lost, whose repeat is then refused because of it.
  `script/3` says how the next writes are answered:

    * `:ok` - as the server would;
    * `{:stored, answer}` - carried out, but answered with `answer`;
    * `{:lost, answer}` - not carried out, and answered with `answer`;
    * `{:held, answer}` - answered with `answer` while the server is still
      working on it, and carried out by `release/1`;
    * `{:overtaken, document, answer}` - not carried out, as another client
      stored `document` there first, and answered with `answer`.

  An `answer` is a status, the reason of a transport error (`:timeout`,
  `:closed`), or the exception the HTTP client returned. A write whose precondition fails is a 412 under `:ok` and
  `:stored`.

  Like a live server it does not give back the bytes it was sent: it writes a
  rule's parts in an order of its own, spells out the default `INTERVAL`,
  and adds a property. Its reads carry the ETag it holds writes to, unless
  `start/2` is told otherwise.
  """

  alias ExUnit.Callbacks

  @base_url "https://caldav.example.com"

  @type server :: pid()
  @type answer :: pos_integer() | Exception.t() | term()
  @type step ::
          :ok
          | {:stored, answer()}
          | {:lost, answer()}
          | {:held, answer()}
          | {:overtaken, String.t(), answer()}

  @doc """
  Starts a server holding `documents`, by href, each under the ETag
  `"etag-1"`. `etags` says what a read makes of it: `:strong` sends it as it
  is, `:weak` as a proxy that compresses the answer rewrites it, and
  `:none` sends none.
  """
  @spec start(%{String.t() => String.t()}, :strong | :weak | :none) :: server()
  def start(documents, etags \\ :strong) do
    state = %{
      etags: etags,
      held: [],
      resources: Map.new(documents, fn {href, document} -> {href, {document, 1}} end),
      version: 1,
      scripts: %{},
      log: []
    }

    server =
      Callbacks.start_supervised!(%{
        id: make_ref(),
        start: {Agent, :start_link, [fn -> state end]}
      })

    Mox.stub(Tymeslot.HTTPClientMock, :get, fn url, headers, _opts ->
      request(server, :get, url, nil, headers)
    end)

    Mox.stub(Tymeslot.HTTPClientMock, :head, fn url, headers, _opts ->
      request(server, :head, url, nil, headers)
    end)

    Mox.stub(Tymeslot.HTTPClientMock, :put, fn url, body, headers, _opts ->
      request(server, :put, url, body, headers)
    end)

    Mox.stub(Tymeslot.HTTPClientMock, :delete, fn url, headers, _opts ->
      request(server, :delete, url, nil, headers)
    end)

    server
  end

  @doc "How the next requests of `method` are answered; any after them, as `:ok`."
  @spec script(server(), :get | :put | :delete, [step()]) :: :ok
  def script(server, method, steps),
    do: Agent.update(server, &put_in(&1, [:scripts, method], steps))

  @doc "Carries out the writes `{:held, answer}` left unfinished, oldest first."
  @spec release(server()) :: :ok
  def release(server) do
    Agent.update(server, fn state ->
      state.held
      |> Enum.reverse()
      |> Enum.reduce(%{state | held: []}, fn {method, href, body, headers}, state ->
        {_response, state} = carry_out(state, method, href, body, headers)
        state
      end)
    end)
  end

  @doc "Stores `document` at `href`, as another client would."
  @spec store(server(), String.t(), String.t()) :: :ok
  def store(server, href, document), do: Agent.update(server, &stored(&1, href, document))

  @doc "Moves the resource at `from` to `to`, as another client would."
  @spec move(server(), String.t(), String.t()) :: :ok
  def move(server, from, to) do
    Agent.update(server, fn state ->
      {{document, _version}, resources} = Map.pop!(state.resources, from)
      stored(%{state | resources: resources}, to, document)
    end)
  end

  @doc "Deletes the resource at `href`, as another client would."
  @spec remove(server(), String.t()) :: :ok
  def remove(server, href),
    do: Agent.update(server, &%{&1 | resources: Map.delete(&1.resources, href)})

  @doc """
  What the server holds now, by collection, as the `:resources` of the account
  `Tymeslot.Test.CalDAVAccountStub` plays.
  """
  @spec by_collection(server()) :: %{String.t() => [{String.t(), String.t(), String.t()}]}
  def by_collection(server) do
    server
    |> Agent.get(& &1.resources)
    |> Enum.map(fn {href, {document, version}} -> {href, document, etag(version)} end)
    |> Enum.group_by(fn {href, _document, _etag} -> Path.dirname(href) <> "/" end)
  end

  @doc "The document at `href`, or `nil`."
  @spec document(server(), String.t()) :: String.t() | nil
  def document(server, href) do
    case Agent.get(server, & &1.resources[href]) do
      {document, _version} -> document
      nil -> nil
    end
  end

  @doc "The hrefs of every resource stored."
  @spec hrefs(server()) :: [String.t()]
  def hrefs(server), do: Agent.get(server, &(&1.resources |> Map.keys() |> Enum.sort()))

  @doc "The requests made, oldest first, as `{method, href}`."
  @spec requests(server()) :: [{atom(), String.t()}]
  def requests(server), do: Agent.get(server, &Enum.reverse(&1.log))

  defp request(server, method, @base_url <> href, body, headers) do
    headers = Map.new(headers, fn {name, value} -> {String.downcase(name), value} end)
    # `%40` and `@` name one resource.
    href = URI.decode(href)

    Agent.get_and_update(server, fn state ->
      {step, state} = next_step(%{state | log: [{method, href} | state.log]}, method)
      respond(step, state, method, href, body, headers)
    end)
  end

  defp next_step(state, method) do
    case state.scripts[method] do
      [step | rest] -> {step, put_in(state, [:scripts, method], rest)}
      _none -> {:ok, state}
    end
  end

  defp respond({:lost, answer}, state, _method, _href, _body, _headers),
    do: {answer(answer), state}

  defp respond({:held, answer}, state, method, href, body, headers),
    do: {answer(answer), %{state | held: [{method, href, body, headers} | state.held]}}

  defp respond({:overtaken, document, answer}, state, _method, href, _body, _headers),
    do: {answer(answer), stored(state, href, document)}

  defp respond(step, state, method, href, body, headers) do
    case {carry_out(state, method, href, body, headers), step} do
      {{%Req.Response{status: 412} = refused, state}, _step} -> {{:ok, refused}, state}
      {{_response, state}, {:stored, answer}} -> {answer(answer), state}
      {{response, state}, :ok} -> {{:ok, response}, state}
    end
  end

  defp answer(status) when is_integer(status), do: {:ok, response(status)}
  defp answer(%{__exception__: true} = error), do: {:error, error}
  defp answer(reason), do: {:error, %Req.TransportError{reason: reason}}

  defp carry_out(state, method, href, body, headers) do
    current = state.resources[href]

    cond do
      not precondition_holds?(current, headers) ->
        {response(412), state}

      method == :put ->
        {response(if(current, do: 204, else: 201)), stored(state, href, rewritten(body))}

      is_nil(current) ->
        {response(404), state}

      method == :delete ->
        {response(204), %{state | resources: Map.delete(state.resources, href)}}

      method in [:get, :head] ->
        {document, version} = current
        body = if method == :get, do: document, else: ""
        {response(200, body, etag_header(state.etags, version)), state}
    end
  end

  defp precondition_holds?(current, %{"if-none-match" => "*"}), do: is_nil(current)
  defp precondition_holds?(current, %{"if-match" => "*"}), do: not is_nil(current)
  defp precondition_holds?(nil, %{"if-match" => _etag}), do: false
  defp precondition_holds?({_document, version}, %{"if-match" => etag}), do: etag == etag(version)
  defp precondition_holds?(_current, _headers), do: true

  defp stored(state, href, document) do
    version = state.version + 1
    resources = Map.put(state.resources, href, {document, version})
    %{state | version: version, resources: resources}
  end

  defp etag(version), do: ~s("etag-#{version}")

  defp etag_header(:strong, version), do: %{"etag" => [etag(version)]}
  defp etag_header(:weak, version), do: %{"etag" => ["W/" <> etag(version)]}
  defp etag_header(:none, _version), do: %{}

  defp response(status, body \\ "", headers \\ %{}),
    do: %Req.Response{status: status, body: body, headers: headers}

  defp rewritten(document) do
    document
    |> String.split("\r\n")
    |> Enum.map_join("\r\n", fn
      "RRULE:" <> rule -> "RRULE:" <> rewritten_rule(rule)
      "BEGIN:VEVENT" -> "BEGIN:VEVENT\r\nX-SERVER-REVISION:1"
      line -> line
    end)
  end

  defp rewritten_rule(rule) do
    parts = String.split(rule, ";")

    interval =
      if Enum.any?(parts, &String.starts_with?(&1, "INTERVAL=")), do: [], else: ["INTERVAL=1"]

    Enum.join(interval ++ Enum.reverse(parts), ";")
  end
end
