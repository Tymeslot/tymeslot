defmodule TymeslotWeb.OnboardingLive.StepTelemetry do
  @moduledoc """
  Counts the host's way through the onboarding wizard:
  `[:tymeslot, :onboarding, :step]`, once for each step shown (`:viewed`) and
  once for each step the host got through (`:completed`).

  The wizard is the only place that sees a step, so the event is emitted here
  rather than by the onboarding context. A debug route replays the wizard
  for a developer and is not counted.
  """

  alias TymeslotWeb.OnboardingLive.StepConfig

  @doc """
  Emits the event for `step`, unless the socket is on a debug route. A step
  outside `StepConfig.steps/0` is reported as `:other`.
  """
  @spec track(Phoenix.LiveView.Socket.t(), StepConfig.step(), :viewed | :completed) :: :ok
  def track(%{assigns: %{live_action: action}}, _step, _kind)
      when action in [:debug_welcome, :debug_step],
      do: :ok

  def track(_socket, step, kind) when kind in [:viewed, :completed] do
    step = if step in StepConfig.steps(), do: step, else: :other
    :telemetry.execute([:tymeslot, :onboarding, :step], %{count: 1}, %{step: step, action: kind})
  end
end
