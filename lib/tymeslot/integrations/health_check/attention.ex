defmodule Tymeslot.Integrations.HealthCheck.Attention do
  @moduledoc """
  Classifies whether an integration needs its owner's attention.

  The calendar and video contexts call this directly. It sits apart from
  `Tymeslot.Integrations.HealthCheck` because that module runs the probes,
  and a probe loads integrations through both contexts.
  """

  alias Tymeslot.Integrations.HealthCheck.Monitor

  @doc """
  Canonical attention classification for an integration given its current
  health state, following the single precedence ladder used across the
  dashboard: paused → needs_reauth → unhealthy → healthy. A calendar paused
  by the system (`Tymeslot.Integrations.Calendar.SystemPause`) is paused,
  although still active.
  """
  @spec attention_status(map(), Monitor.health_state() | nil) ::
          :paused | :needs_reauth | :unhealthy | :ok
  def attention_status(%{is_active: false}, _health), do: :paused
  def attention_status(%{paused_by_system_at: %DateTime{}}, _health), do: :paused
  def attention_status(%{needs_reauth: true}, _health), do: :needs_reauth
  def attention_status(_integration, %{status: :unhealthy}), do: :unhealthy
  def attention_status(_integration, _health), do: :ok
end
