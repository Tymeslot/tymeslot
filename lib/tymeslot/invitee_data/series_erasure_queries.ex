defmodule Tymeslot.InviteeData.SeriesErasureQueries do
  @moduledoc """
  Finds the booking series (`booking_series`) an erasure or the retention
  purge clears, and clears their booker's name and email, for
  `Tymeslot.InviteeData`, beside `Tymeslot.InviteeData.InviteeDataQueries`,
  whose `scope` and placeholder address they share. A cleared series is kept
  and marked `invitee_data_erased_at`.

  Pure data access.
  """

  import Ecto.Query

  alias Tymeslot.BookingSeries.SeriesSchema, as: Series
  alias Tymeslot.InviteeData.InviteeDataQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.ParticipantSchema, as: Participant
  alias Tymeslot.Meetings.SeatHoldSchema, as: SeatHold
  alias Tymeslot.Repo

  @doc """
  Clears the series `email`, already lower-cased, booked within `scope`. The
  series' sessions are the person's own bookings, erased with it.
  """
  @spec scrub_for_email(String.t(), InviteeDataQueries.scope(), DateTime.t()) ::
          {non_neg_integer(), nil}
  def scrub_for_email(email, scope, %DateTime{} = now) do
    from(s in Series, where: fragment("lower(?)", s.attendee_email) == ^email)
    |> scope_series(scope)
    |> scrub(now)
  end

  @doc """
  Clears the series that the meetings `ids` (or seats on them) belong to,
  once every session of the series is erased (`finished/1`). Run after the
  meetings are scrubbed, in the same transaction, so the last session to age
  out takes its series with it.
  """
  @spec scrub_finished([binary()], DateTime.t()) :: {non_neg_integer(), nil}
  def scrub_finished(meeting_ids, %DateTime{} = now),
    do: meeting_ids |> finished() |> scrub(now)

  @doc """
  Clears the series last changed before `cutoff` that have no session at
  all: a paid package whose checkout was never paid, whose seat holds are
  released and in time deleted without a seat to age out with. A series whose
  holds still wait for their payment is left alone.
  """
  @spec scrub_never_booked_before(DateTime.t(), DateTime.t()) :: {non_neg_integer(), nil}
  def scrub_never_booked_before(%DateTime{} = cutoff, %DateTime{} = now) do
    meetings = from(m in Meeting, where: m.series_id == parent_as(:series).id, select: 1)
    seats = from(p in Participant, where: p.series_id == parent_as(:series).id, select: 1)

    open_holds =
      from(h in SeatHold,
        where: h.series_id == parent_as(:series).id and h.status == :held,
        select: 1
      )

    never_booked =
      from(s in Series,
        as: :series,
        where: s.updated_at < ^cutoff,
        where: not exists(meetings) and not exists(seats) and not exists(open_holds)
      )

    scrub(never_booked, now)
  end

  @doc """
  The series the meetings `ids` (or seats on them) belong to whose every
  session is erased (`invitee_data_erased_at` on its meeting), as a query.
  """
  @spec finished([binary()]) :: Ecto.Query.t()
  def finished(meeting_ids) do
    booked =
      from(m in Meeting,
        where: m.id in ^meeting_ids and not is_nil(m.series_id),
        select: m.series_id
      )

    seated =
      from(p in Participant,
        where: p.meeting_id in ^meeting_ids and not is_nil(p.series_id),
        select: p.series_id
      )

    unerased_meeting =
      from(m in Meeting,
        where: m.series_id == parent_as(:series).id and is_nil(m.invitee_data_erased_at),
        select: 1
      )

    unerased_seat =
      from(p in Participant,
        join: m in assoc(p, :meeting),
        where: p.series_id == parent_as(:series).id and is_nil(m.invitee_data_erased_at),
        select: 1
      )

    from(s in Series,
      as: :series,
      where: s.id in subquery(booked) or s.id in subquery(seated),
      where: not exists(unerased_meeting) and not exists(unerased_seat)
    )
  end

  # The name and email cannot be null, so they take the placeholder a seat's
  # do. A series already erased is left as it is.
  defp scrub(query, now) do
    query
    |> where([s], is_nil(s.invitee_data_erased_at))
    |> update([s],
      set: [
        attendee_name: "",
        attendee_email:
          fragment("'erased-' || ?::text || ?", s.id, ^InviteeDataQueries.erased_suffix()),
        invitee_data_erased_at: ^now,
        updated_at: ^now
      ]
    )
    |> Repo.update_all([])
  end

  defp scope_series(query, :all), do: query

  defp scope_series(query, host_user_id) when is_integer(host_user_id),
    do: where(query, [s], s.organizer_user_id == ^host_user_id)
end
