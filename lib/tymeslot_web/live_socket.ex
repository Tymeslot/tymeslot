defmodule TymeslotWeb.LiveSocket do
  @moduledoc """
  The LiveView socket, with a ceiling on how fast one connection may send.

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
  """

  use Phoenix.LiveView.Socket

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias TymeslotWeb.Helpers.ClientIP

  defoverridable handle_in: 2

  # `super` stays in tail position so that this function leaves no frame on the
  # stack of an exception Phoenix raises decoding a client's frame:
  # `Tymeslot.Infrastructure.ErrorTracking.UndecodableFrame` recognises those
  # by the function they are attributed to.
  @spec handle_in({binary(), keyword()}, {map(), Phoenix.Socket.t()}) ::
          {:ok, tuple()} | {:reply, atom(), tuple(), tuple()} | {:stop, term(), tuple()}
  def handle_in({payload, opts} = message, state) do
    case charge(opts[:opcode], payload) do
      :ok ->
        super(message, state)

      {:error, :rate_limited, _message} ->
        log_flood(state)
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

  # One process serves one connection, over WebSocket and long polling alike.
  defp charge(_opcode, _payload), do: RateLimiter.check(:live_socket_frames, inspect(self()))

  defp log_flood({_transport_state, socket}) do
    SecurityLogger.log_security_event(
      "liveview_event_flood",
      %{
        ip_address: ClientIP.get_from_transport(socket),
        user_agent: socket.private.connect_info[:user_agent]
      },
      :warning
    )
  end
end
