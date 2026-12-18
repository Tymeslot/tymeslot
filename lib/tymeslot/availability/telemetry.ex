defmodule Tymeslot.Availability.Telemetry do
  @moduledoc """
  Telemetry events for availability: what it costs to compute the times a
  booking page offers, and how hosts set their hours up.
  """

  @type entry :: :date | :range | :week | :days | :starts
  @type source :: :schedule | :sessions | :demo
  @type action ::
          :schedule_created
          | :schedule_duplicated
          | :time_off_added
          | :date_override_set
          | :extra_hours_added
          | :break_added

  # Set while a computation of this process is being timed.
  @computing {__MODULE__, :computing}

  @doc """
  Times `fun`, one answer from `Tymeslot.Availability.Offer`, as the span
  `[:tymeslot, :availability, :compute]` and returns its result.

  `entry` names the question asked and `source` where the answer comes from:
  the host's schedule, a fixed-date type's planned sessions or a demo. The stop
  event carries `result` (`:ok` for `{:ok, _}`, else `:error`).

  One question can be answered through others (a week of slots asks for each
  day, a range asks for the week). Only the outermost is timed: a computation
  that starts while another of the same process is running is just run.
  """
  @spec compute(entry(), source(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def compute(entry, source, fun) when is_function(fun, 0) do
    if Process.get(@computing) do
      fun.()
    else
      Process.put(@computing, true)

      try do
        :telemetry.span(
          [:tymeslot, :availability, :compute],
          %{entry: entry, source: source},
          fn ->
            result = fun.()
            {result, %{entry: entry, source: source, result: result_tag(result)}}
          end
        )
      after
        Process.delete(@computing)
      end
    end
  end

  @doc """
  Emits `[:tymeslot, :availability, :configured]` for a change a host made to
  their availability.
  """
  @spec configured(action()) :: :ok
  def configured(action)
      when action in [
             :schedule_created,
             :schedule_duplicated,
             :time_off_added,
             :date_override_set,
             :extra_hours_added,
             :break_added
           ] do
    :telemetry.execute([:tymeslot, :availability, :configured], %{count: 1}, %{action: action})
  end

  @doc """
  As `configured/1` when `result` is `{:ok, _}`; returns `result` either way,
  so a write can end a pipeline with it.
  """
  @spec configured(result, action()) :: result when result: term()
  def configured({:ok, _value} = result, action) do
    configured(action)
    result
  end

  def configured(result, _action), do: result

  defp result_tag({:ok, _value}), do: :ok
  defp result_tag(_error), do: :error
end
