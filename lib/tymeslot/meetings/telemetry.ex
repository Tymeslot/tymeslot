defmodule Tymeslot.Meetings.Telemetry do
  @moduledoc """
  Telemetry events emitted by the meetings domain for what is not a booking:
  a meeting the host made themselves, and a guest's answer to an invitation.

  Metadata carries only tags with a small fixed set of values.
  """

  @typedoc "How the host made a meeting: on the calendar, from a poll, or as a planned session."
  @type via :: :ad_hoc | :poll | :planned_session

  @typedoc "How a guest's answer ended."
  @type rsvp_result :: :ok | :invalid | :closed | :full | :rate_limited

  @doc """
  Emits `[:tymeslot, :meeting, :created_by_host]` for a meeting the host made
  without a booker: `:ad_hoc` from the dashboard calendar, `:poll` by
  confirming a poll, `:planned_session` by planning a session of a fixed-date
  type.
  """
  @spec created_by_host(via()) :: :ok
  def created_by_host(via) when via in [:ad_hoc, :poll, :planned_session] do
    :telemetry.execute([:tymeslot, :meeting, :created_by_host], %{count: 1}, %{via: via})
  end

  @doc """
  Emits `[:tymeslot, :guest, :rsvp]` for a guest answering their invitation
  (`response` is what they answered), with how it ended: `:ok`, `:rate_limited`,
  `:closed` for a meeting that takes no more answers, `:full` for a yes with no
  seat left, and `:invalid` for a link that matches no invitation. A refusal
  by the rate limit, which never reaches the invitation, is reported through
  `guest_rsvp_rate_limited/1`.
  """
  @spec guest_rsvp(:accepted | :declined, {:ok, term()} | {:error, term()}) :: :ok
  def guest_rsvp(response, result) when response in [:accepted, :declined],
    do: emit_rsvp(response, rsvp_result(result))

  @doc "Emits `[:tymeslot, :guest, :rsvp]` for an answer the rate limit refused."
  @spec guest_rsvp_rate_limited(:accepted | :declined) :: :ok
  def guest_rsvp_rate_limited(response) when response in [:accepted, :declined],
    do: emit_rsvp(response, :rate_limited)

  defp emit_rsvp(response, result) do
    :telemetry.execute([:tymeslot, :guest, :rsvp], %{count: 1}, %{
      response: response,
      result: result
    })
  end

  defp rsvp_result({:ok, _guest}), do: :ok
  defp rsvp_result({:error, :meeting_closed}), do: :closed
  defp rsvp_result({:error, :full}), do: :full
  defp rsvp_result({:error, _not_found_or_invalid}), do: :invalid
end
