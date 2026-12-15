defmodule Tymeslot.Infrastructure.CorrelationId do
  @moduledoc """
  The correlation id that ties together the log lines and errors of one
  request or job.

  An HTTP request gets its id from `TymeslotWeb.Plugs.CorrelationId`, a
  LiveView from `TymeslotWeb.Hooks.LoggerMetadataHook` and an Oban job from
  `Tymeslot.Infrastructure.ObanLogger`; each keeps it in the process
  dictionary, where code with no conn or socket at hand reads it.
  """

  alias Ecto.UUID

  @correlation_id_key :correlation_id
  # Every id that reaches a log line, an error context or a response header must
  # match this: bounded, and free of anything that could forge a log line or
  # inject markup.
  @id_format ~r/\A[A-Za-z0-9_\-]{8,128}\z/

  @doc """
  Returns whether `id` is acceptable as a correlation or request id: 8 to 128
  characters of ASCII letters, digits, underscores and hyphens.
  """
  @spec valid?(term()) :: boolean()
  def valid?(id) when is_binary(id), do: Regex.match?(@id_format, id)
  def valid?(_id), do: false

  @doc """
  Generates a new correlation ID.

  Uses a UUID v4 for uniqueness.
  """
  @spec generate() :: String.t()
  def generate do
    UUID.generate()
  end

  @doc """
  Gets the correlation ID from the current process dictionary.

  This is useful for background jobs and GenServers.
  """
  @spec get_from_process() :: String.t() | nil
  def get_from_process do
    Process.get(@correlation_id_key)
  end

  @doc """
  Sets the correlation ID in the current process dictionary.
  """
  @spec put_in_process(String.t()) :: String.t()
  def put_in_process(correlation_id) do
    Process.put(@correlation_id_key, correlation_id)
    correlation_id
  end

  @doc """
  Removes the correlation ID from the current process dictionary, for a
  process that is reused across requests.
  """
  @spec clear_process() :: :ok
  def clear_process do
    Process.delete(@correlation_id_key)
    :ok
  end
end
