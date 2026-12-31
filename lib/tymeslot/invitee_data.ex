defmodule Tymeslot.InviteeData do
  @moduledoc """
  Erasure and retention of the personal data invitees give a host: the
  people who book a meeting, take a group seat, are added as a guest, or
  answer a poll, the people a host lists on a draft poll, and the people a
  host addresses an invitation link to.

  Two paths remove it, and both anonymise rather than delete, so a host's
  meeting history and statistics (time, meeting type, status, how the booking
  was found) survive:

    * `erase/1` and `erase_for_host/2` act on one person's request, found by
      email. An operator runs either from a release shell: `erase/1` for a
      person who asks the deployment itself, across every host, and
      `erase_for_host/2` for one who asks a single host, which keeps to that
      host's meetings and polls.
    * `anonymise_expired/1` is the retention purge, run daily by
      `Tymeslot.Workers.DataRetentionWorker` with `invitee_data_days` (two
      years by default). It clears every meeting that ended before the window,
      with its seats, guests and booking payments, and the participants of
      every poll whose last proposed time did. A draft poll last saved before
      the window loses the invitees it held, a booking series loses its
      booker's name and email once its last session is cleared, and an
      invitation link last changed before it, whose meetings all ended
      before it, loses the name and email it was addressed to; the link
      itself is kept.

  A draft poll's invitees are not yet participants, so an erasure takes the
  person off the draft's list rather than anonymising them. An invitation
  link addressed to the person, or that they booked through (whatever name
  or address it was addressed to), loses its name and email but keeps its
  token and status, so the host's list of links still adds up.

  An erasure removes only that person's own entries. The guests a booker
  added are people in their own right and are left as they are, until their
  meeting ages out or they ask themselves.

  Upcoming bookings are refused rather than erased: a confirmed meeting with
  its invitee's address removed could no longer be cancelled, moved or
  reminded about. Cancel them first, then erase. An open seat checkout (a
  seat hold still `held` inside its window,
  `Tymeslot.Meetings.SeatHolds.overdue_cutoff/1`) is refused the same way,
  since its payment could still turn it into a seat. A `held` hold past its
  window (one the sweeper has yet to settle, or keeps failing to), or on a
  meeting already past or released, does not block: it is kept for the
  sweeper, with what this person gave on it cleared, and settles into the
  30-day prune.

  A booking still held for email confirmation is neither refused nor named:
  the host has not been told of it. It is released, silently as a disowned
  hold is (`Tymeslot.Meetings.EmailVerification.release/1`, or
  `release_seat/1` for a group seat, which voids a slot it alone was
  holding), and then erased, so a late click on the confirmation link
  cannot confirm a booking with no one behind it.

  Seat holds are deleted rather than anonymised: a settled hold, naming the
  person as its booker or as one of its guests, holds nothing a host's
  history needs (a paid booker's seat lives on as a participant), and the
  retention worker deletes them a month after they settle anyway
  (`Tymeslot.Meetings.SeatHolds.prune_settled/1`).

  A booking series holds its booker's name and email too. An erasure clears
  the series booked under the address, and the purge clears a series with
  the last of its sessions; either marks it `invitee_data_erased_at`. A paid
  package never paid for has no session to go with, so the purge clears its
  series once the window has passed since it closed.

  Booking payments keep their amounts for the statutory period
  (`Tymeslot.FinancialRetention`); only the attendee's name and
  email are cleared.

  The cached copy of the host's calendar (`provider_calendar_events`) is left
  alone. It mirrors the host's own calendar, is pruned about 395 days after
  the event, and a sync can restore a cleared row for as long as the original
  exists. For a full erasure the host deletes the event from their calendar,
  and the next sync removes the copy.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Clock
  alias Tymeslot.InviteeData.InviteeDataQueries, as: Queries
  alias Tymeslot.InviteeData.SeatHoldErasureQueries
  alias Tymeslot.InviteeData.SeriesErasureQueries
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo

  @batch_size 500

  @type counts :: %{
          meetings: non_neg_integer(),
          participants: non_neg_integer(),
          guests: non_neg_integer(),
          poll_participants: non_neg_integer(),
          draft_polls: non_neg_integer(),
          invitations: non_neg_integer(),
          booking_payments: non_neg_integer(),
          seat_holds: non_neg_integer(),
          series: non_neg_integer(),
          deliveries: non_neg_integer()
        }

  @type erase_error :: :invalid_email | {:upcoming_meetings, [String.t()]}

  @doc """
  Erases everything held under `email` for every host. For an operator
  answering an erasure request, from a release shell.
  """
  @spec erase(String.t()) :: {:ok, counts()} | {:error, erase_error()}
  def erase(email), do: do_erase(email, :all)

  @doc """
  Erases everything `email` gave the host `host_user_id`, and nothing they
  gave anyone else. For an operator carrying out a request a host received,
  from a release shell: no page offers it.
  """
  @spec erase_for_host(integer(), String.t()) :: {:ok, counts()} | {:error, erase_error()}
  def erase_for_host(host_user_id, email) when is_integer(host_user_id),
    do: do_erase(email, host_user_id)

  @doc """
  Anonymises the invitee data of meetings and polls that ended more than
  `days` days ago, and clears the invitees of drafts and the names and
  emails of invitation links left before then. Returns
  `{anonymised_count, nil}`, the shape
  `DataRetentionWorker` expects; a window that is not a positive number of
  days anonymises nothing.
  """
  @spec anonymise_expired(integer()) :: {non_neg_integer(), nil}
  def anonymise_expired(days) when is_integer(days) and days > 0 do
    now = DateTime.truncate(Clock.utc_now(), :second)
    cutoff = DateTime.add(now, -days, :day)

    meetings =
      drain(
        fn -> Queries.meeting_ids_ended_before(cutoff, @batch_size) end,
        &expire_meetings(&1, now)
      )

    poll_participants =
      drain(
        fn -> Queries.poll_participant_ids_ended_before(cutoff, @batch_size) end,
        &(&1 |> Queries.scrub_poll_participants(now) |> elem(0))
      )

    draft_polls = count(Queries.clear_draft_invitees_saved_before(cutoff))
    invitations = count(Queries.clear_invitations_before(cutoff, now))

    never_booked = count(SeriesErasureQueries.scrub_never_booked_before(cutoff, now))

    {meetings + poll_participants + draft_polls + invitations + never_booked, nil}
  end

  def anonymise_expired(_days), do: {0, nil}

  defp do_erase(email, scope) when is_binary(email) do
    case email |> String.trim() |> String.downcase() do
      "" -> {:error, :invalid_email}
      normalised -> erase_normalised(normalised, scope)
    end
  end

  defp do_erase(_email, _scope), do: {:error, :invalid_email}

  defp erase_normalised(email, scope) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    result =
      announce_released(
        Repo.transaction(fn ->
          case Queries.upcoming_meeting_uids(email, scope, now, SeatHolds.overdue_cutoff(now)) do
            [] -> {release_holds(email, scope), erase_rows(email, scope, now)}
            uids -> Repo.rollback({:upcoming_meetings, uids})
          end
        end)
      )

    log_erasure(result, scope)
    result
  end

  # The holds, one-to-one bookings and group seats alike, are released inside
  # the erasure's transaction, and the time they free announced only once it
  # commits (`announce_released/1`).
  defp release_holds(email, scope) do
    bookings =
      email
      |> Queries.held_meetings_for_attendee(scope)
      |> Enum.flat_map(fn meeting ->
        case EmailVerification.release_in_transaction(meeting) do
          {:ok, released} -> [released.organizer_user_id]
          {:error, :not_awaiting_verification} -> []
        end
      end)

    seats =
      email
      |> Queries.held_seats_for_email(scope)
      |> Enum.flat_map(fn seat ->
        case EmailVerification.release_seat_in_transaction(seat) do
          {:ok, slot} -> [slot]
          {:error, :not_awaiting_verification} -> []
        end
      end)

    {bookings, seats}
  end

  defp announce_released({:ok, {{organiser_ids, slots}, erased}}) do
    organiser_ids |> Enum.uniq() |> Enum.each(&Availability.changed/1)
    slots |> Enum.uniq_by(& &1.id) |> Enum.each(&EmailVerification.announce_seat_released/1)
    {:ok, erased}
  end

  defp announce_released({:error, _reason} = error), do: error

  defp erase_rows(email, scope, now) do
    meeting_ids = Queries.meeting_ids_for_attendee(email, scope)
    participants = Queries.participant_rows_for_email(email, scope)
    guests = Queries.guest_rows_for_email(email, scope)
    poll_participant_ids = Queries.poll_participant_ids_for_email(email, scope)

    touched_meetings =
      Enum.uniq(
        meeting_ids ++ Enum.map(participants, &elem(&1, 1)) ++ Enum.map(guests, &elem(&1, 1))
      )

    %{
      meetings: count(Queries.scrub_meetings(meeting_ids, now)),
      participants:
        count(Queries.scrub_participants({:ids, Enum.map(participants, &elem(&1, 0))}, now)),
      guests: count(Queries.scrub_guests({:ids, Enum.map(guests, &elem(&1, 0))}, now)),
      poll_participants: count(Queries.scrub_poll_participants(poll_participant_ids, now)),
      draft_polls: count(Queries.remove_draft_invitee(email, scope)),
      invitations: count(Queries.scrub_invitations(email, meeting_ids, scope, now)),
      booking_payments: count(Queries.scrub_booking_payments({:email, email, scope}, now)),
      seat_holds:
        count(SeatHoldErasureQueries.delete_settled_for_email(email, scope)) +
          count(SeatHoldErasureQueries.scrub_held_for_email(email, scope, now)),
      series: count(SeriesErasureQueries.scrub_for_email(email, scope, now)),
      deliveries: Queries.delete_deliveries(touched_meetings)
    }
  end

  defp expire_meetings(meeting_ids, now) do
    {:ok, count} =
      Repo.transaction(fn ->
        Queries.scrub_participants({:meetings, meeting_ids}, now)
        Queries.scrub_guests({:meetings, meeting_ids}, now)
        Queries.delete_deliveries(meeting_ids)
        scrubbed = count(Queries.scrub_meetings(meeting_ids, now, erased_at: now))
        Queries.scrub_booking_payments({:meetings, meeting_ids}, now)
        SeriesErasureQueries.scrub_finished(meeting_ids, now)
        scrubbed
      end)

    count
  end

  # Runs `fetch` and `process` until `fetch` returns a short batch. Each
  # processed batch drops out of what `fetch` selects, so this terminates.
  defp drain(fetch, process, total \\ 0) do
    case fetch.() do
      [] ->
        total

      ids when length(ids) < @batch_size ->
        total + process.(ids)

      ids ->
        drain(fetch, process, total + process.(ids))
    end
  end

  defp count({count, _rows}), do: count

  defp log_erasure({:ok, counts}, scope),
    do:
      Logger.info(
        "Erased invitee data",
        Keyword.merge(Map.to_list(counts), host_user_id: host(scope))
      )

  defp log_erasure({:error, {:upcoming_meetings, uids}}, scope),
    do:
      Logger.info("Refused to erase invitee data with upcoming meetings",
        host_user_id: host(scope),
        upcoming_count: length(uids)
      )

  defp host(:all), do: nil
  defp host(host_user_id), do: host_user_id
end
