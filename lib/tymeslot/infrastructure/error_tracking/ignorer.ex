defmodule Tymeslot.Infrastructure.ErrorTracking.Ignorer do
  @moduledoc """
  Keeps client errors out of ErrorTracker: 4xx exceptions raised while
  serving a request or a LiveView, by the rule in
  `Tymeslot.Infrastructure.ErrorTracking.ClientError` (the same exception
  raised in a job or any other process is tracked, bar LiveView's
  `ReloadError`, which is ignored wherever it comes from), and events no
  `handle_event/3` clause matches, by the rule in
  `Tymeslot.Infrastructure.ErrorTracking.UnmatchedEvent`, and requests whose
  client closed the connection before the response was sent, by the rule in
  `Tymeslot.Infrastructure.ErrorTracking.ClientClosure`, and queries
  PostgreSQL refused for a character it cannot store (a null byte a visitor
  sent), by the rule in
  `Tymeslot.Infrastructure.ErrorTracking.UnencodableInput`, and LiveView
  socket frames a client sent that the server could not decode, by the rule
  in `Tymeslot.Infrastructure.ErrorTracking.UndecodableFrame`. Last, it drops the
  occurrences of one error beyond the per-minute cap of
  `Tymeslot.Infrastructure.ErrorTracking.Throttle`; asked last, so ignored
  noise never uses up an error's allowance.

  ErrorTracker calls this without a rescue, from telemetry handlers that
  telemetry detaches on the first raise, so a bug here must never escape: it
  would switch error tracking off until the next restart. Any failure is
  logged and the error is tracked.
  """

  @behaviour ErrorTracker.Ignorer

  alias Tymeslot.Infrastructure.ErrorTracking.ClientClosure
  alias Tymeslot.Infrastructure.ErrorTracking.ClientError
  alias Tymeslot.Infrastructure.ErrorTracking.Throttle
  alias Tymeslot.Infrastructure.ErrorTracking.UndecodableFrame
  alias Tymeslot.Infrastructure.ErrorTracking.UnencodableInput
  alias Tymeslot.Infrastructure.ErrorTracking.UnmatchedEvent
  alias Tymeslot.Infrastructure.Logging.LogFormat

  require Logger

  @impl ErrorTracker.Ignorer
  def ignore?(error, context) do
    ClientError.client_error_kind?(error.kind, context) or
      UnmatchedEvent.error?(error.kind, error.reason) or
      ClientClosure.error?(error.kind, error.reason, context) or
      UnencodableInput.error?(error.kind, error.reason, context) or
      UndecodableFrame.error?(error.source_function, context) or
      not Throttle.allow?(error.fingerprint)
  rescue
    exception ->
      Logger.warning("ErrorTracker ignorer failed; tracking the error",
        exception: LogFormat.reason(exception.__struct__)
      )

      false
  end
end
