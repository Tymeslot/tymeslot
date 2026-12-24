defmodule TymeslotWeb.Live.Scheduling.Telemetry do
  @moduledoc """
  Telemetry events for what a visitor meets on a booking page: the times it
  offers, the steps of the booking they complete, and the embed that frames
  the page.

  Pages that book nothing, or that the host is looking at, are not counted: a
  demo, the organiser viewing their own page (through a verified preview or
  signed in as them), and a page whose URL only claims preview mode.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Demo
  alias Tymeslot.Themes.Telemetry, as: ThemeTelemetry
  alias TymeslotWeb.Live.Scheduling.PreviewMode

  @type read :: :day | :week
  @type slots_result :: :available | :empty | :error | :rate_limited

  @type embed_outcome :: :allowed | :preview | :rejected

  @type embed_reason ::
          :none
          | :invalid_token
          | :expired_token
          | :missing_origin
          | :origin_not_allowed
          | :profile_not_found
          | :other

  # The facts `Journey.facts/0` ships; one a deployment adds is `:other`.
  @facts [:meeting_type, :length, :slot, :series, :answers, :attendee]

  @embed_reasons [
    :invalid_token,
    :expired_token,
    :missing_origin,
    :origin_not_allowed,
    :profile_not_found
  ]

  @doc """
  Emits `[:tymeslot, :booking_flow, :slots_loaded]` for the times a visitor's
  page asked for, one day's (`:day`) or a week's (`:week`), with the `result`
  they met: `:available` (some time is free), `:empty`, `:error` (the read
  failed) or `:rate_limited` (the visitor read too often). The measurement
  `slots` is how many times came back.
  """
  @spec slots_loaded(Socket.t(), read(), {:ok, list() | map()} | {:error, term()}) :: :ok
  def slots_loaded(%Socket{} = socket, read, outcome) when read in [:day, :week] do
    if visitor?(socket) do
      {result, slots} = classify(outcome)

      :telemetry.execute(
        [:tymeslot, :booking_flow, :slots_loaded],
        %{count: 1, slots: slots},
        %{result: result, read: read}
      )
    end

    :ok
  end

  @doc """
  Emits `[:tymeslot, :booking_flow, :step_completed]` for each of `facts`, the
  things a booking collects, that the visitor has completed on the page of
  `socket`, tagged with the page's `theme` and whether it is `embedded`.

  Each is counted once per page view: the facts reported are kept in the
  `:journey_reported` assign of the socket returned.
  """
  @spec steps_completed(Socket.t(), [atom()]) :: Socket.t()
  def steps_completed(%Socket{} = socket, facts) do
    reported = socket.assigns[:journey_reported] || MapSet.new()
    fresh = Enum.reject(facts, &MapSet.member?(reported, &1))

    if fresh != [] and visitor?(socket) do
      Enum.each(fresh, &step_completed(socket, &1))
      assign(socket, :journey_reported, MapSet.union(reported, MapSet.new(fresh)))
    else
      socket
    end
  end

  defp step_completed(%Socket{assigns: assigns}, fact) do
    :telemetry.execute([:tymeslot, :booking_flow, :step_completed], %{count: 1}, %{
      fact: if(fact in @facts, do: fact, else: :other),
      theme: ThemeTelemetry.tag(assigns[:theme_key]),
      embedded: assigns[:embedded] == true
    })
  end

  @doc """
  Emits `[:tymeslot, :embed, :render]` for an embedded booking page: whether
  it was `:allowed` on the site framing it, shown as the dashboard's own
  `:preview`, or `:rejected`. A rejection names its `reason` as a class
  (never the framing site's origin); anything else is `:none`.
  """
  @spec embed_render(embed_outcome(), atom()) :: :ok
  def embed_render(outcome, reason \\ :none) when outcome in [:allowed, :preview, :rejected] do
    :telemetry.execute([:tymeslot, :embed, :render], %{count: 1}, %{
      outcome: outcome,
      reason: embed_reason(outcome, reason)
    })
  end

  defp embed_reason(:rejected, :invalid), do: :invalid_token
  defp embed_reason(:rejected, :expired), do: :expired_token
  defp embed_reason(:rejected, reason) when reason in @embed_reasons, do: reason
  defp embed_reason(:rejected, _reason), do: :other
  defp embed_reason(_outcome, _reason), do: :none

  @doc """
  True when the page's viewer is a visitor whose steps are counted: not a
  demo, not the organiser of the page, and not a theme preview.
  """
  @spec visitor?(Socket.t()) :: boolean()
  def visitor?(%Socket{} = socket) do
    not (Demo.demo_mode?(socket) or PreviewMode.organiser_viewing?(socket) or
           socket.assigns[:theme_preview] == true)
  end

  defp classify({:ok, slots}) when is_map(slots),
    do: slots |> Map.values() |> Enum.map(&length/1) |> Enum.sum() |> classify_count()

  defp classify({:ok, slots}) when is_list(slots), do: classify_count(length(slots))
  defp classify({:error, :rate_limited}), do: {:rate_limited, 0}
  defp classify({:error, _reason}), do: {:error, 0}

  defp classify_count(0), do: {:empty, 0}
  defp classify_count(count), do: {:available, count}
end
