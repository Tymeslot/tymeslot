defmodule TymeslotWeb.LiveSocket do
  @moduledoc """
  The LiveView socket, with a ceiling on how fast one address may connect and
  on how fast one connection may send.

  ## Frames

  A client holding a socket can push events as fast as it can write frames,
  and each one runs on the server. Handlers known to be costly charge a named
  limit of their own; this is the ceiling over all the others. It limits
  volume only, in a bucket no other limit shares.

  It sits on the connection rather than in an `on_mount` hook because a
  LiveView's `:handle_event` hooks never see an event aimed at one of its
  LiveComponents (`phx-target`), which is most of the dashboard. Every text
  frame is counted: events for views and components, live navigation, joins and
  heartbeats. So is every binary frame, which can name any topic and event just
  as a text one can, except an upload's chunks: a fast connection sends more of
  those than the budget allows, and the upload's own size limit bounds them.

  The budget (`:live_socket_frames` in `Tymeslot.Security.RateLimiter.Limits`)
  belongs to the connection, never to the address: an embedded booking page
  may have a whole company behind one address. It has to stay well
  above the fastest a page sends by itself, which is a key held down in a field
  with an undebounced `phx-change`: around 30 frames a second at the usual
  repeat rate, so 300 in ten seconds. An input that can fire once per display
  refresh, such as a range slider, needs a `phx-debounce`: dragged for ten
  seconds on a 240 Hz screen it could send 2,400.

  A connection over its budget is logged once, as a `liveview_event_flood`
  security event, and closed. The LiveView client reconnects by itself and
  recovers its forms.

  ## Connects

  A client gets a fresh frame budget with every connection, so connections
  are limited too, by address (`:live_socket_connects`), before one is held
  open or a LiveView can mount on it. The address comes from the connect info:
  Phoenix dispatches sockets ahead of every endpoint plug, `RemoteIp` included.

  A refused connect spends nothing. The LiveView client retries every few
  seconds until it gets in, so if refusals counted, a company whose clients all
  reconnect after a deploy would hold its own address over the limit for as
  long as they kept trying. As it is, the whole budget gets in every window.

  Refusals are logged as a `liveview_connect_flood` security event, at most
  once a minute for each address (`:live_socket_connect_log`), since a client
  needs no login to cause one.

  ## Bans

  Sockets bypass `TymeslotWeb.Plugs.RejectBannedSourcePlug`, so a source
  `Tymeslot.Security.Ban` has banned is refused here: at connect, and on its
  next frame if the ban came while it held a connection. `Ban` logs those
  refusals itself, as `ban_enforced` security events, at most once a minute for
  each ban.

  ## Logging

  Phoenix writes a line for every connect, accepted or refused, with the
  client's parameters and nothing to tell whose it is. It is a debug line here:
  the refusals that matter are the security events above.

  The size of a frame is bounded where the sockets are declared, in
  `TymeslotWeb.Endpoint`.
  """

  use Phoenix.LiveView.Socket, log: :debug

  alias Phoenix.Socket
  alias Tymeslot.Security.Ban
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias TymeslotWeb.Helpers.ClientIP

  defoverridable handle_in: 2

  @spec connect(map(), Phoenix.Socket.t(), map()) :: {:ok, Phoenix.Socket.t()} | :error
  def connect(_params, socket, connect_info) do
    ip = ClientIP.get_from_transport(connect_info)

    with :ok <- Ban.check(ip, %{user_agent: connect_info[:user_agent], surface: :live_socket}),
         :ok <- RateLimiter.consume(:live_socket_connects, ip, 1) do
      {:ok, Socket.assign(socket, :client_ip, ip)}
    else
      {:banned, _retry_after_ms} ->
        :error

      {:error, {:rate_limited, _remaining}} ->
        if RateLimiter.consume(:live_socket_connect_log, ip, 1) == :ok,
          do: log_flood("liveview_connect_flood", connect_info)

        :error
    end
  end

  # `super` stays in tail position so that this function leaves no frame on the
  # stack of an exception Phoenix raises decoding a client's frame:
  # `Tymeslot.Infrastructure.ErrorTracking.UndecodableFrame` recognises those
  # by the function they are attributed to.
  @spec handle_in({binary(), keyword()}, {map(), Phoenix.Socket.t()}) ::
          {:ok, tuple()} | {:reply, atom(), tuple(), tuple()} | {:stop, term(), tuple()}
  def handle_in({payload, opts} = message, {_transport_state, socket} = state) do
    with :ok <- Ban.check(socket.assigns.client_ip, %{surface: :live_socket}),
         :ok <- charge(opts[:opcode], payload) do
      super(message, state)
    else
      {:banned, _retry_after_ms} ->
        {:stop, {:shutdown, :banned}, state}

      {:error, :rate_limited, _message} ->
        log_flood("liveview_event_flood", socket.private.connect_info)
        {:stop, {:shutdown, :event_flood}, state}
    end
  end

  # An upload chunk, by the header `Phoenix.Socket.V2.JSONSerializer` reads: the
  # push marker, the sizes of the join ref, ref, topic and event, then those four.
  defp charge(
         :binary,
         <<0, join_ref_size, ref_size, topic_size, 5,
           _refs::binary-size(join_ref_size + ref_size), "lvu:",
           _upload_ref::binary-size(topic_size - 4), "chunk", _data::binary>>
       ),
       do: :ok

  # One process serves one connection.
  defp charge(_opcode, _payload), do: RateLimiter.check(:live_socket_frames, inspect(self()))

  defp log_flood(event_type, connect_info) do
    SecurityLogger.log_security_event(
      event_type,
      %{
        ip_address: ClientIP.get_from_transport(connect_info),
        user_agent: connect_info[:user_agent]
      },
      :warning
    )
  end
end
