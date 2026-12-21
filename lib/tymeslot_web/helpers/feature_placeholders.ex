defmodule TymeslotWeb.Helpers.FeaturePlaceholders do
  @moduledoc """
  The components a deployment registers to stand in for a feature the host's
  plan does not include, under `config :tymeslot, :feature_placeholder_components`.

  Core registers none, so a self-hosted install falls back to whatever each
  screen shows without one.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Features

  @doc "The component registered for `feature`, or nil."
  @spec component(atom()) :: module() | nil
  def component(feature) do
    # A keyword list or a map: bracket access reads both, and nil too.
    AppEnv.get_env(:tymeslot, :feature_placeholder_components)[feature]
  end

  @doc """
  The component to show a host in place of meeting payments: the one
  registered for `:meeting_payments` when their plan is what refuses them,
  and nil otherwise. Payments switched off by the operator, or a plan that
  could not be looked up, are not something an upgrade changes.
  """
  @spec meeting_payments(integer()) :: module() | nil
  def meeting_payments(user_id) do
    if component = component(:meeting_payments) do
      case Features.meeting_payments_access(user_id) do
        {:error, :insufficient_plan} -> component
        _allowed_or_other_reason -> nil
      end
    end
  end
end
