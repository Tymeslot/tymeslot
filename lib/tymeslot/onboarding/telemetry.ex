defmodule Tymeslot.Onboarding.Telemetry do
  @moduledoc """
  Telemetry events emitted by the onboarding domain: how a host kept their
  booking link, and what they do with the dashboard's setup checklist and
  tour. The wizard's own steps are counted by
  `TymeslotWeb.OnboardingLive.StepTelemetry`, which sees them.
  """

  alias Tymeslot.Onboarding

  @type dashboard_item :: :tour | :checklist | String.t()
  @type dashboard_action :: :seen | :ticked | :unticked | :dismissed

  @doc """
  Emits `[:tymeslot, :onboarding, :link_kept]` for the keep that completed
  onboarding, with the `method` the host kept their link by (one of
  `Tymeslot.Onboarding.keep_methods/0`).
  """
  @spec link_kept(String.t()) :: :ok
  def link_kept(method) when is_binary(method) do
    :telemetry.execute([:tymeslot, :onboarding, :link_kept], %{count: 1}, %{
      method: keep_method(method)
    })
  end

  @doc """
  Emits `[:tymeslot, :onboarding, :dashboard_setup]` for a host's change to the
  dashboard's setup help: the tour seen, a manual checklist item ticked or
  unticked, or the whole checklist dismissed. `item` is `:tour`,
  `:checklist` or one of the manual items (`Tymeslot.Onboarding.manual_dashboard_setup_items/0`).
  """
  @spec dashboard_setup(dashboard_item() | String.t(), dashboard_action()) :: :ok
  def dashboard_setup(item, action) when action in [:seen, :ticked, :unticked, :dismissed] do
    :telemetry.execute([:tymeslot, :onboarding, :dashboard_setup], %{count: 1}, %{
      item: dashboard_item(item),
      action: action
    })
  end

  # The allowlists are the context's own, so a new method or item is counted
  # without a second list to keep in step. A tag stays the string the list
  # holds.
  defp keep_method(method), do: if(method in Onboarding.keep_methods(), do: method, else: :other)

  defp dashboard_item(item) when item in [:tour, :checklist], do: item

  defp dashboard_item(item) when is_binary(item),
    do: if(item in Onboarding.manual_dashboard_setup_items(), do: item, else: :other)

  defp dashboard_item(_other), do: :other
end
