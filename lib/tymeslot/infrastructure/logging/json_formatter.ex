defmodule Tymeslot.Infrastructure.Logging.JsonFormatter do
  @moduledoc """
  Writes production's JSON log lines, for the stdout handler
  (`config/runtime.exs`) and the rotating file (`FileSink`) alike, so that the
  two cannot differ in what a line carries.

  `LoggerJSON.Formatters.Basic` does the encoding. Every metadata field a call
  site or the process sets goes onto the line; what Logger and OTP add
  themselves is kept only where it says something:

    * `application`, `domain`, `mfa`, `pid`, `gl` and the `conn` and `socket`
      structs never do, and are left out of every line. They are still on the
      event, where handlers and filters read them.
    * `file` and `line` lead to the code behind a problem, so a line of
      `:warning` or above has them. On the routine lines below that they cost
      about a seventh of the log's size, and the message says as much.
  """

  alias LoggerJSON.Formatters.Basic

  @excluded_keys [:application, :conn, :domain, :gl, :mfa, :pid, :socket]
  @source_location_keys [:file, :line]

  @doc "The `:formatter` value of a `:logger` handler that writes these lines."
  @spec new() :: {module(), map()}
  def new do
    {Basic, config} = Basic.new(metadata: {:all_except, @excluded_keys})
    {__MODULE__, config}
  end

  @doc "Formats one log event; called by the handler."
  @spec format(:logger.log_event(), map()) :: iodata()
  def format(%{level: level, meta: meta} = event, config) do
    meta =
      if :logger.compare_levels(level, :warning) == :lt,
        do: Map.drop(meta, @source_location_keys),
        else: meta

    Basic.format(%{event | meta: meta}, config)
  end
end
