defmodule Tymeslot.Meetings.MeetingAnalyticsQueries do
  @moduledoc """
  Aggregate queries over organisers' meetings: booking volume, attribution
  by `utm_source` and converting visitors for the analytics dashboard
  (composed into user-facing figures by `Tymeslot.Analytics` through the
  `Tymeslot.Meetings` context), and which organisers have had a real
  booking.

  Every count reads only meetings the organiser may see
  (`MeetingState.where_visible_to_organiser/1`): a booking that never
  verified, or never got past payment, never counts, before or after it
  expires. A verified or paid one counts from its `inserted_at`, as any
  booking does.

  `count_bookings/3` counts meetings, so a group session counts once however
  many people booked it. The attribution counts read bookers instead
  (`attributed_bookings/3`), as each arrived their own way.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Repo

  @doc """
  Returns the count of bookings created for an organizer within the given
  window. Used by the analytics dashboard to compute conversion rate.

  A session the host planned on a fixed-date type
  (`Tymeslot.Meetings.PlannedSessions`) is a row before anyone books it, so
  it counts only once someone has signed up for it, and in the window its
  first live participant signed up in rather than the one the host planned
  it in: a slot a first booker creates is inserted when they book, and a
  planned session counts the same way. A seat awaiting its booker's email
  verification is not a sign-up yet (`ParticipantQueries.where_visible/1`).
  """
  @spec count_bookings(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  def count_bookings(organizer_user_id, %DateTime{} = from, %DateTime{} = to) do
    from(m in Meeting, as: :meeting)
    |> where([m], m.organizer_user_id == ^organizer_user_id)
    |> MeetingState.where_visible_to_organiser()
    |> where(
      [meeting: m],
      (not m.planned and m.inserted_at >= ^from and m.inserted_at <= ^to) or
        (m.planned and
           exists(
             ParticipantQueries.where_visible(
               from(p in ParticipantSchema,
                 where:
                   p.meeting_id == parent_as(:meeting).id and is_nil(p.cancelled_at) and
                     p.inserted_at >= ^from and p.inserted_at <= ^to,
                 select: 1
               )
             )
           ) and
           not exists(
             ParticipantQueries.where_visible(
               from(p in ParticipantSchema,
                 where:
                   p.meeting_id == parent_as(:meeting).id and is_nil(p.cancelled_at) and
                     p.inserted_at < ^from,
                 select: 1
               )
             )
           ))
    )
    |> Repo.aggregate(:count, :id)
  end

  @doc """
  The bookings made on `meetings` (a query whose first binding is the
  meeting) within the window, one row per booker, each with its
  `utm_source`, `visitor_hash` and `booked_at`. A query, for the counts
  here and in `Tymeslot.Analytics.ReconciliationQueries` to aggregate.

  A one-to-one booking's attribution is on its meeting row, a seat's on its
  participant. A new group slot stores none of its own, so a group meeting
  row that holds one is from before seats recorded theirs: it describes
  whoever opened the slot, and counts once, for them.

  A seat its booker cancelled still counts, as a cancelled one-to-one
  booking does. One left behind by a move does not: its attribution went with
  the booker to their new seat, which counts from when they first booked
  (`ParticipantSchema.move_away_changeset/2`). A seat awaiting its booker's
  email verification is not a booking yet.
  """
  @spec attributed_bookings(Ecto.Queryable.t(), DateTime.t(), DateTime.t()) :: Ecto.Query.t()
  def attributed_bookings(meetings, %DateTime{} = from, %DateTime{} = to) do
    visible = MeetingState.where_visible_to_organiser(meetings)

    seats =
      visible
      |> join(:inner, [m], p in subquery(seats_booked(from, to)), on: p.meeting_id == m.id)
      |> select([_m, p], %{
        utm_source: p.utm_source,
        visitor_hash: p.visitor_hash,
        booked_at: p.booked_at
      })

    visible
    |> where([m], m.inserted_at >= ^from and m.inserted_at <= ^to)
    |> select([m], %{
      utm_source: m.utm_source,
      visitor_hash: m.visitor_hash,
      booked_at: m.inserted_at
    })
    |> union_all(^seats)
  end

  defp seats_booked(from, to) do
    ParticipantSchema
    |> ParticipantQueries.where_visible()
    |> where(
      [p],
      coalesce(p.booked_at, p.inserted_at) >= type(^from, :utc_datetime) and
        coalesce(p.booked_at, p.inserted_at) <= type(^to, :utc_datetime)
    )
    |> select([p], %{
      meeting_id: p.meeting_id,
      utm_source: p.utm_source,
      visitor_hash: p.visitor_hash,
      booked_at: coalesce(p.booked_at, p.inserted_at)
    })
  end

  defp attributed_to_organiser(organizer_user_id, from, to) do
    bookings =
      Meeting
      |> where([m], m.organizer_user_id == ^organizer_user_id)
      |> attributed_bookings(from, to)

    from(b in subquery(bookings))
  end

  @doc """
  Returns the count of bookings grouped by `utm_source` for an organizer
  within the given window, one per booker (`attributed_bookings/3`). Only
  returns rows where `utm_source` is set. Intended as a primitive for
  analytics composition: callers should not interpret the shape, and use
  `Tymeslot.Analytics.attribution_table/3` instead.
  """
  @spec count_by_utm_source(integer(), DateTime.t(), DateTime.t()) :: [
          %{utm_source: String.t(), bookings: non_neg_integer()}
        ]
  def count_by_utm_source(organizer_user_id, %DateTime{} = from, %DateTime{} = to) do
    organizer_user_id
    |> attributed_to_organiser(from, to)
    |> where([b], not is_nil(b.utm_source))
    |> group_by([b], b.utm_source)
    |> select([b], %{utm_source: b.utm_source, bookings: count()})
    |> Repo.all()
  end

  @doc """
  Counts distinct converting visitors (bookers carrying a `visitor_hash`) for
  an organizer within the window. See `Tymeslot.Meetings.count_converting_visitors/3`.
  """
  @spec count_converting_visitors(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  def count_converting_visitors(organizer_user_id, %DateTime{} = from, %DateTime{} = to) do
    organizer_user_id
    |> attributed_to_organiser(from, to)
    |> select([b], count(b.visitor_hash, :distinct))
    |> Repo.one() || 0
  end

  @doc """
  Returns distinct converting-visitor counts grouped by `utm_source` for an
  organizer within the window. Only rows where both `utm_source` and
  `visitor_hash` are set.
  """
  @spec converting_visitors_by_utm_source(integer(), DateTime.t(), DateTime.t()) :: [
          %{utm_source: String.t(), converting_visitors: non_neg_integer()}
        ]
  def converting_visitors_by_utm_source(organizer_user_id, %DateTime{} = from, %DateTime{} = to) do
    organizer_user_id
    |> attributed_to_organiser(from, to)
    |> where([b], not is_nil(b.utm_source))
    |> where([b], not is_nil(b.visitor_hash))
    |> group_by([b], b.utm_source)
    |> select([b], %{
      utm_source: b.utm_source,
      converting_visitors: count(b.visitor_hash, :distinct)
    })
    |> Repo.all()
  end

  @doc """
  Of `organizer_user_ids`, those who have had at least one real booking: a
  meeting, not cancelled, booked by someone other than the organiser.

  A one-to-one meeting qualifies when its attendee is not the organiser. A
  group meeting leaves its attendee columns empty and holds its bookers as
  participant rows, so it qualifies when at least one participant still
  holding a seat is not the organiser. A host booking their own page as a
  test is left out: such a booking carries no test flag, and the organiser's
  own address is the closest signal there is.
  """
  @spec organisers_with_real_booking([integer()]) :: [integer()]
  def organisers_with_real_booking([]), do: []

  def organisers_with_real_booking(organizer_user_ids) when is_list(organizer_user_ids) do
    Meeting
    |> where([m], m.organizer_user_id in ^organizer_user_ids)
    |> where([m], m.status != :cancelled)
    |> MeetingState.where_visible_to_organiser()
    |> where(
      [m],
      m.attendee_email != m.organizer_email or
        m.id in subquery(meetings_with_foreign_participant())
    )
    |> distinct(true)
    |> select([m], m.organizer_user_id)
    |> Repo.all()
  end

  defp meetings_with_foreign_participant do
    ParticipantQueries.where_visible(
      from(p in ParticipantSchema,
        join: gm in Meeting,
        on: gm.id == p.meeting_id,
        where: is_nil(p.cancelled_at) and p.email != gm.organizer_email,
        select: p.meeting_id
      )
    )
  end
end
