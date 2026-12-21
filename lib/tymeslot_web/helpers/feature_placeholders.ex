defmodule TymeslotWeb.Helpers.FeaturePlaceholders do
  @moduledoc """
  The components a deployment registers to stand in for a feature the host's
  plan does not include, under `config :tymeslot, :feature_placeholder_components`.

  Core registers none, so a self-hosted install falls back to whatever each
  screen shows without one.
  """

  alias Tymeslot.AppEnv

  @doc "The component registered for `feature`, or nil."
  @spec component(atom()) :: module() | nil
  def component(feature) do
    # A keyword list or a map: bracket access reads both, and nil too.
    AppEnv.get_env(:tymeslot, :feature_placeholder_components)[feature]
  end
end
