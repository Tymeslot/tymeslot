defmodule Tymeslot.Infrastructure.ErrorTracking.UndecodableFrame do
  @moduledoc """
  Recognises a LiveView WebSocket frame the server could not decode: text
  that is not JSON, or JSON that is not the array a `2.0.0` frame is.

  The LiveView JavaScript client never sends one. A hand-built client can,
  and the socket's serializer raises while reading it, which ends that
  client's own socket and nothing else. It is bad input, not a fault in the
  system, and is neither stored nor alerted on
  (`Tymeslot.Infrastructure.ErrorTracking.Ignorer`).

  The rule reads what ErrorTracker keeps of the exception, the function it
  attributes it to, plus the context, and requires both:

    * the function is one that decodes an incoming frame: the `2.0.0`
      serializer's decoding functions, or `Jason.decode!/2`, which that
      serializer calls on a text frame and which raises for text that is
      not JSON;
    * the context is the WebSocket of one of the endpoint's LiveView
      sockets (`request.path` is `/live/websocket` or
      `/embed-live/websocket`). A frame is decoded in the process that
      upgraded that request, whose only application code on the way there,
      `TymeslotWeb.LiveSocket.handle_in/2`, ends in a tail call and leaves no
      frame, so ErrorTracker attributes the exception to the first frame of
      its stack.

  A serializer function that encodes an outgoing message, or `Jason.decode!/2`
  raised anywhere else, is recorded as usual. Should Phoenix rename its
  private decoding functions, the rule stops matching and the errors are
  recorded again, never the other way round.

  Every function here is total, since its caller runs in telemetry handlers:
  anything unexpected answers `false`, which means "record it".
  """

  @decoders [
    "Phoenix.Socket.V2.JSONSerializer.decode!/2",
    "Phoenix.Socket.V2.JSONSerializer.decode_text/1",
    "Phoenix.Socket.V2.JSONSerializer.decode_binary/1",
    "Jason.decode!/2"
  ]

  @socket_paths ["/live/websocket", "/embed-live/websocket"]

  @doc """
  Returns true when ErrorTracker attributes an exception to `source_function`
  (`"Module.function/arity"`) and `context` shows it arose reading a frame a
  client sent to a LiveView WebSocket.
  """
  @spec error?(String.t() | nil, map()) :: boolean()
  def error?(source_function, %{"request.path" => path})
      when source_function in @decoders and path in @socket_paths,
      do: true

  def error?(_source_function, _context), do: false
end
