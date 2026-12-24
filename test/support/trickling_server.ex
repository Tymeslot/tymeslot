defmodule Tymeslot.Test.TricklingServer do
  @moduledoc """
  A real HTTP server that answers at once and then never quite finishes: it
  sends the whole body and goes on with a newline every few milliseconds, so a
  timeout that starts afresh with every chunk never fires.

  It gives up after `:for_ms` (3 seconds), so a caller with no limit of its own
  ends with the complete answer rather than hanging the suite: assert on the
  error, not only on how long the call took.

  With `redirect: true` it answers every request, after `:delay_ms`, with a
  redirect to itself.

  Clear `:req_test_plug` in the test, or the request never reaches a socket.
  """

  alias ExUnit.Callbacks
  alias Plug.Conn

  @behaviour Plug

  @chunk_every_ms 20

  @doc "Starts the server under the test's supervisor and returns its URL."
  @spec start(keyword()) :: String.t()
  def start(opts \\ []) do
    server =
      Callbacks.start_supervised!(
        {Bandit,
         plug: {__MODULE__, opts},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/"
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    if opts[:redirect], do: redirect(conn, opts), else: trickle(conn, opts)
  end

  defp redirect(conn, opts) do
    pause(Keyword.get(opts, :delay_ms, 100))

    conn
    |> Conn.put_resp_header("location", "http://127.0.0.1:#{conn.port}/")
    |> Conn.send_resp(307, "")
  end

  defp trickle(conn, opts) do
    ends_at = now() + Keyword.get(opts, :for_ms, 3_000)
    conn = Conn.send_chunked(conn, 200)
    {:ok, conn} = Conn.chunk(conn, Keyword.get(opts, :body, "ok"))
    keep_trickling(conn, ends_at)
  end

  defp keep_trickling(conn, ends_at) do
    pause(@chunk_every_ms)

    with true <- now() < ends_at,
         {:ok, conn} <- Conn.chunk(conn, "\n") do
      keep_trickling(conn, ends_at)
    else
      _done_or_client_gone -> conn
    end
  end

  # The server's own pace, not a wait for anything the test does.
  defp pause(ms), do: receive(do: (:never -> :ok), after: (ms -> :ok))

  defp now, do: System.monotonic_time(:millisecond)
end
