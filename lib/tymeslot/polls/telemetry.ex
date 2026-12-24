defmodule Tymeslot.Polls.Telemetry do
  @moduledoc """
  Telemetry events for the meeting poll journey: a host proposing times,
  guests answering, the host settling on one.
  """

  @type stage :: :drafted | :created | :voted | :confirmed

  @doc """
  Emits `[:tymeslot, :poll, :activity]` for one step of a poll's life:
  `:drafted` (a draft saved for the first time), `:created` (a poll made
  open to answers, straight away or by publishing a draft), `:voted` (a guest
  saved their responses) and `:confirmed` (the host chose a time and the
  meeting was made).
  """
  @spec activity(stage()) :: :ok
  def activity(stage) when stage in [:drafted, :created, :voted, :confirmed] do
    :telemetry.execute([:tymeslot, :poll, :activity], %{count: 1}, %{stage: stage})
  end

  @doc """
  As `activity/1` when `result` is `{:ok, _}`; returns `result` either way,
  so a context function can end a pipeline with it.
  """
  @spec activity(result, stage()) :: result when result: term()
  def activity({:ok, _value} = result, stage) do
    activity(stage)
    result
  end

  def activity(result, _stage), do: result
end
