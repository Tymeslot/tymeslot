defmodule Tymeslot.MeetingPayments.SeatPaymentQueries do
  @moduledoc """
  Queries for the payments of group seats (`booking_payments` rows with
  `seat_payment` set): found by the seat hold they were opened for or the
  participant they paid for, locked, linked to a seat once paid, and moved
  with a seat. The rest of the table's queries are in
  `Tymeslot.MeetingPayments.BookingPaymentQueries`.
  """

  import Ecto.Query

  alias Ecto.UUID
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Repo

  @doc """
  The seat payment that paid for the participant `participant_id`, or `nil`
  for a free seat or an id that names nobody.
  """
  @spec by_participant_id(term()) :: BookingPaymentSchema.t() | nil
  def by_participant_id(participant_id) do
    case cast_id(participant_id) do
      {:ok, uuid} ->
        # One at most: `booking_payments_participant_id_index` is unique over
        # seat payments.
        BookingPaymentSchema
        |> where([b], b.participant_id == ^uuid and b.seat_payment)
        |> Repo.one()

      {:error, :not_found} ->
        nil
    end
  end

  @doc "The payment opened for the seat hold `hold_id`, or `nil`. A malformed id returns `nil`."
  @spec by_seat_hold_id(term()) :: BookingPaymentSchema.t() | nil
  def by_seat_hold_id(hold_id) do
    case cast_id(hold_id) do
      {:ok, uuid} -> Repo.get_by(BookingPaymentSchema, seat_hold_id: uuid)
      {:error, :not_found} -> nil
    end
  end

  @doc """
  As `by_seat_hold_id/1`, holding the row `FOR UPDATE` for the rest of the
  current transaction. Must be called inside a `Repo.transaction/1`.
  """
  @spec lock_by_seat_hold_id(term()) :: BookingPaymentSchema.t() | nil
  def lock_by_seat_hold_id(hold_id) do
    case cast_id(hold_id) do
      {:ok, uuid} ->
        BookingPaymentSchema
        |> where([b], b.seat_hold_id == ^uuid)
        |> lock("FOR UPDATE")
        |> Repo.one()

      {:error, :not_found} ->
        nil
    end
  end

  @doc """
  The one payment of the package booked as the series `series_id`, or `nil`.

  It belongs to the hold of the package's first date, and once paid also to
  the seat that hold became. Either finds it: a hold is pruned some time after
  it settled, and one never paid for has no seat.
  """
  @spec by_package_series_id(term()) :: BookingPaymentSchema.t() | nil
  def by_package_series_id(series_id) do
    case cast_id(series_id) do
      {:ok, uuid} ->
        lead =
          from(h in SeatHoldSchema,
            where: h.series_id == ^uuid and h.series_position == 1,
            select: h.id
          )

        seats = from(p in ParticipantSchema, where: p.series_id == ^uuid, select: p.id)

        BookingPaymentSchema
        |> where([b], b.seat_payment)
        |> where([b], b.seat_hold_id in subquery(lead) or b.participant_id in subquery(seats))
        |> Repo.one()

      {:error, :not_found} ->
        nil
    end
  end

  @doc """
  The seat payments of the seats still live on the group meeting
  `meeting_id`, oldest first: each linked to a participant who has not
  cancelled. A package's payment is not one of them, being for its other dates
  too (`list_for_packages_on/2`). A payment whose hold never became a seat (no
  participant: its hold was refused or released before converting) and the
  payment of a participant who has left are not returned.
  """
  @spec list_for_live_seats(Ecto.UUID.t()) :: [BookingPaymentSchema.t()]
  def list_for_live_seats(meeting_id) do
    BookingPaymentSchema
    |> join(:inner, [b], p in assoc(b, :participant))
    |> join(:left, [b, p], s in assoc(p, :series))
    |> where([b, p], b.meeting_id == ^meeting_id and b.seat_payment and is_nil(p.cancelled_at))
    |> where([b, p, s], is_nil(s.id) or s.mode != :package)
    |> order_by([b], asc: b.inserted_at, asc: b.id)
    |> Repo.all()
  end

  @doc """
  The payments `host_user_id` took for the packages with a live seat on any of
  the meetings `meeting_ids`, each once with its series, oldest first. Found
  through the package's seats, whichever of its dates is asked about.
  """
  @spec list_for_packages_on([binary()], integer()) :: [
          {BookingPaymentSchema.t(), SeriesSchema.t()}
        ]
  def list_for_packages_on(meeting_ids, host_user_id) do
    booked =
      from(p in ParticipantSchema,
        where: p.meeting_id in ^meeting_ids and is_nil(p.cancelled_at),
        select: p.series_id
      )

    Repo.all(
      from(b in BookingPaymentSchema,
        join: payer in assoc(b, :participant),
        join: s in assoc(payer, :series),
        where: b.seat_payment and b.host_user_id == ^host_user_id,
        where: s.mode == :package and s.id in subquery(booked),
        order_by: [asc: b.inserted_at, asc: b.id],
        select: {b, s}
      )
    )
  end

  @doc """
  How many dates of each of the packages `series_ids` are still to come at
  `now`, by series id: seats not given up on a meeting not started, either
  still going ahead or among `withdrawn_ids`. A package with none is absent.
  """
  @spec count_package_dates_to_come([binary()], [binary()], DateTime.t()) ::
          %{binary() => pos_integer()}
  def count_package_dates_to_come(series_ids, withdrawn_ids, %DateTime{} = now) do
    query =
      from(p in ParticipantSchema,
        join: m in assoc(p, :meeting),
        where: p.series_id in ^series_ids and is_nil(p.cancelled_at),
        where: m.start_time > ^now,
        where: m.id in ^withdrawn_ids or m.status not in ^MeetingState.released(),
        group_by: p.series_id,
        select: {p.series_id, count(p.id)}
      )

    query |> Repo.all() |> Map.new()
  end

  @doc "Whether `payment` paid for a package: its seat is one of a package's dates."
  @spec for_package?(BookingPaymentSchema.t()) :: boolean()
  def for_package?(%BookingPaymentSchema{participant_id: nil}), do: false

  def for_package?(%BookingPaymentSchema{participant_id: participant_id}) do
    Repo.exists?(
      from(p in ParticipantSchema,
        join: s in assoc(p, :series),
        where: p.id == ^participant_id and s.mode == :package
      )
    )
  end

  @doc """
  Points the seat payment of the participant `old_participant_id` at
  `new_participant` on `new_meeting`, in one update, returning how many
  rows it moved (0 for a free seat).

  The update locks the payment row, and its caller already holds the
  meeting locks of the move: meetings first, payment after, the reverse of
  the order a webhook takes (`Tymeslot.MeetingPayments.Webhooks.LockedPayment`: payment, then
  meeting). That is safe only because no webhook for a converted seat's
  payment (the only kind this moves) takes a meeting lock: a dispute or a
  refund event locks the payment alone. A future webhook handler that
  locks a meeting under a converted seat's payment must keep it so, or
  take its locks in this order, or it can deadlock with a seat move.
  """
  @spec move_to_participant(binary(), %{id: binary()}, %{id: binary()}) :: non_neg_integer()
  def move_to_participant(old_participant_id, %{id: participant_id}, %{id: meeting_id})
      when is_binary(old_participant_id) do
    {count, _rows} =
      BookingPaymentSchema
      |> where([b], b.participant_id == ^old_participant_id and b.seat_payment)
      |> Repo.update_all(
        set: [
          participant_id: participant_id,
          meeting_id: meeting_id,
          updated_at: DateTime.utc_now(:second)
        ]
      )

    count
  end

  @doc """
  Whether a seat checkout of a host's is still pending: a booker holds seats
  on one of their group meetings, which may have been confirmed by others
  already, and has not yet paid.
  """
  @spec pending_seat_payment_for_host?(integer()) :: boolean()
  def pending_seat_payment_for_host?(host_user_id) do
    BookingPaymentSchema
    |> where([b], b.host_user_id == ^host_user_id and b.seat_payment and b.status == :pending)
    |> Repo.exists?()
  end

  @doc "Links a converted seat payment to its participant and meeting (`BookingPaymentSchema.convert_changeset/2`)."
  @spec link_seat(BookingPaymentSchema.t(), map()) ::
          {:ok, BookingPaymentSchema.t()} | {:error, Ecto.Changeset.t()}
  def link_seat(schema, attrs) do
    schema
    |> BookingPaymentSchema.convert_changeset(attrs)
    |> Repo.update()
  end

  defp cast_id(id) do
    case UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end
end
