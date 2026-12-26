defmodule Tymeslot.Bookings.Telemetry do
  @moduledoc """
  Telemetry events emitted by the booking domain: the committed changes to a
  booking, whichever path made them (the booking page, the dashboard, a
  management link, an emailed link or a calendar sync), and the steps a
  booking passes through on the way (its submission, the host's answer to a
  request, the booker's email verification).

  Metadata carries only tags with a small fixed set of values: an error
  reason is reduced to an allowlisted atom, and anything else reads as
  `:other`, so a new error never becomes a new series. Demo bookings are not
  counted: the simulated orchestrator never reaches these functions.
  """

  @typedoc "What a booking is: a meeting of its own, a seat on a group meeting, or a series."
  @type kind :: :one_to_one | :group_seat | :series

  @typedoc "What held the booking back from being a booking, until it was counted."
  @type gate :: :none | :payment | :approval | :email_verification

  @typedoc "Who ended a booking."
  @type cancelled_by :: :host | :booker | :external_calendar

  @typedoc "What a submission asked for."
  @type submission :: :new | :series | :reschedule

  @typedoc "How a submission ended."
  @type submit_outcome ::
          :confirmed
          | :awaiting_approval
          | :awaiting_verification
          | :payment_required
          | :refused
          | :failed

  # Reasons the booker caused or the booking rules gave: another time or
  # another choice is the way on.
  @refusal_reasons [
    :meeting_type_inactive,
    :meeting_type_not_found,
    :slot_taken,
    :slot_full,
    :session_length_changed,
    :booking_limit_reached,
    :host_not_found,
    :custom_field_errors,
    :meeting_not_found,
    :meeting_cancelled,
    :not_found,
    :invitation_required,
    :invitation_unavailable,
    :series_not_offered,
    :series_required,
    :overlapping_starts,
    :invalid_count,
    :package_changed,
    :package_only,
    :guests_not_allowed_on_series,
    :guests_over_sending_limit,
    :occurrences_unavailable,
    :already_booked,
    :seat_held,
    :already_cancelled,
    :group_meeting_not_reschedulable,
    :managed_by_host,
    :changes_by_host,
    :seat_not_movable,
    :part_of_package,
    :seat_time_unchanged,
    :invalid_datetime,
    :invalid_date,
    :invalid_time,
    :invalid_duration,
    :in_past,
    :not_cancellable,
    :not_reschedulable,
    :too_soon,
    :too_far_ahead
  ]

  # Reasons that mean the system could not do what was asked.
  @failure_reasons [
    :booking_failed,
    :checkout_failed,
    :availability_unverifiable,
    :host_calendar_disconnected,
    :payments_unavailable,
    :failed_to_update_meeting,
    :organizer_required,
    :other
  ]

  @typedoc "Why a submission was refused or failed; `:none` for one that was accepted."
  @type submit_reason ::
          :none
          | unquote(Enum.reduce(Enum.reverse(@refusal_reasons), &{:|, [], [&1, &2]}))
          | unquote(Enum.reduce(Enum.reverse(@failure_reasons), &{:|, [], [&1, &2]}))

  @submissions [:new, :series, :reschedule]

  @blocked_reasons [
    :honeypot,
    :invalid_form,
    :custom_field_errors,
    :too_fast,
    :duplicate,
    :rate_limited,
    :captcha_failed,
    :captcha_unavailable,
    :captcha_insecure_context,
    :recipient_limit,
    :host_cap,
    :preview_expired
  ]

  @typedoc "Why a submission never reached the booking domain."
  @type blocked_reason ::
          unquote(Enum.reduce(Enum.reverse(@blocked_reasons), &{:|, [], [&1, &2]}))

  @doc """
  Emits `[:tymeslot, :booking, :created]` for a successful booking, with its
  `kind` and the `gate` it passed: `:payment` for one held for its payment,
  `:approval` for one held for the host's answer, `:email_verification` for
  one held until the booker confirmed their address, `:none` for one that
  stood at once.

  It fires when the booking counts. One held for its payment or for its
  booker's email verification counts once paid or verified, so a checkout
  abandoned or a hold left unverified is never counted. A request held for
  the host's answer counts when it is made.
  """
  @spec booking_created(kind(), gate()) :: :ok
  def booking_created(kind, gate)
      when kind in [:one_to_one, :group_seat, :series] and
             gate in [:none, :payment, :approval, :email_verification] do
    :telemetry.execute([:tymeslot, :booking, :created], %{count: 1}, %{kind: kind, gate: gate})
  end

  @doc """
  Emits `[:tymeslot, :booking, :cancelled]` once for each of `bookings`
  cancelled bookings, once the cancellation has committed, counting what
  `booking_created/2` counts: a one-to-one meeting is one booking, and a
  group meeting is one for each seat booked on it, so a group meeting with
  no seat left counts none. A one-to-one meeting or a seat still held for
  its payment counts none either. A seat given up on its own counts one,
  including the last seat, whose leaving cancels the meeting. `by` is
  `:host`, `:booker` or, for a booking its calendar event's deletion
  cancelled, `:external_calendar`.
  """
  @spec booking_cancelled(cancelled_by(), non_neg_integer()) :: :ok
  def booking_cancelled(by, bookings \\ 1)
      when by in [:host, :booker, :external_calendar] and is_integer(bookings) and bookings >= 0 do
    for _booking <- 1..bookings//1,
        do: :telemetry.execute([:tymeslot, :booking, :cancelled], %{count: 1}, %{by: by})

    :ok
  end

  @doc """
  The `by` of a cancellation made as `caller` (the `:caller` option the
  cancellation functions take): `:organizer` is the host, anyone else the
  booker.
  """
  @spec cancelled_by(:organizer | :attendee | term()) :: :host | :booker
  def cancelled_by(:organizer), do: :host
  def cancelled_by(_booker), do: :booker

  @doc """
  Emits `[:tymeslot, :booking, :rescheduled]` for a booking moved to a new
  time, with `by: :host` for a time the host chose and `by: :booker` for one
  the booker chose.
  """
  @spec booking_rescheduled(:host | :booker) :: :ok
  def booking_rescheduled(by) when by in [:host, :booker] do
    :telemetry.execute([:tymeslot, :booking, :rescheduled], %{count: 1}, %{by: by})
  end

  @doc """
  Runs `fun`, a booking submission, as the span `[:tymeslot, :booking, :submit]`
  and returns its result. The stop event carries what the `submission` asked
  for, its `outcome` and, for one that was not accepted, the `reason`
  (`:none` for one that was). A reason the booker or the booking rules gave
  is a `:refused` outcome, one the system could not get past a `:failed`
  one. The key is not `kind`, which the span's exception event sets to how
  `fun` failed.
  """
  @spec submit(submission(), (-> result)) :: result when result: term()
  def submit(submission, fun) when submission in @submissions and is_function(fun, 0) do
    :telemetry.span([:tymeslot, :booking, :submit], %{submission: submission}, fn ->
      result = fun.()
      {result, Map.put(submit_result(result), :submission, submission)}
    end)
  end

  @doc """
  Whether a submission that ended with `reason` was refused, for something the
  booker or the booking rules gave, rather than failed. A reason this module
  does not know is a failure.
  """
  @spec refusal?(term()) :: boolean()
  def refusal?(reason), do: reason_tag(reason) in @refusal_reasons

  defp submit_result({:ok, :payment_required, _held}),
    do: %{outcome: :payment_required, reason: :none}

  # A series is as held as its first session.
  defp submit_result({:ok, %{meetings: [%{status: status} | _rest]}}), do: accepted(status)
  defp submit_result({:ok, %{status: status}}), do: accepted(status)
  defp submit_result({:ok, _booked}), do: accepted(:confirmed)

  defp submit_result({:error, reason}) do
    outcome = if refusal?(reason), do: :refused, else: :failed

    %{outcome: outcome, reason: reason_tag(reason)}
  end

  defp submit_result(_unexpected), do: %{outcome: :failed, reason: :other}

  defp accepted(status) when status in [:awaiting_approval, :awaiting_verification],
    do: %{outcome: status, reason: :none}

  defp accepted(_confirmed), do: %{outcome: :confirmed, reason: :none}

  # A refusal such as `{:too_soon, hours}` is tagged by its first element.
  defp reason_tag(reason) when is_tuple(reason) and tuple_size(reason) > 0,
    do: reason |> elem(0) |> reason_tag()

  defp reason_tag(reason) when reason in @refusal_reasons or reason in @failure_reasons,
    do: reason

  defp reason_tag(_unknown), do: :other

  @doc """
  Emits `[:tymeslot, :booking, :submission_blocked]` for a submission of the
  booking form that was stopped before it reached the booking domain.
  """
  @spec submission_blocked(blocked_reason()) :: :ok
  def submission_blocked(reason) when reason in @blocked_reasons do
    :telemetry.execute([:tymeslot, :booking, :submission_blocked], %{count: 1}, %{reason: reason})
  end

  @doc """
  Emits `[:tymeslot, :booking, :request_answered]` for a booking request the
  host approved or declined, or that went unanswered until its deadline. One
  event answers a whole series request.
  """
  @spec request_answered(:approved | :declined | :expired) :: :ok
  def request_answered(outcome) when outcome in [:approved, :declined, :expired] do
    :telemetry.execute([:tymeslot, :booking, :request_answered], %{count: 1}, %{outcome: outcome})
  end

  @doc """
  Emits `[:tymeslot, :booking, :request_withdrawn]` for a booking request that
  ended without an answer before its deadline: `by` is the `:attendee` who took
  it back, `:calendar` when the host deleted its tentative event, or the
  `:organizer` cancelling the request. One event ends a whole series request.
  """
  @spec request_withdrawn(:attendee | :calendar | :organizer) :: :ok
  def request_withdrawn(by) when by in [:attendee, :calendar, :organizer] do
    :telemetry.execute([:tymeslot, :booking, :request_withdrawn], %{count: 1}, %{by: by})
  end

  @doc """
  Emits `[:tymeslot, :booking, :email_verification]` for a step of the booker's
  email verification: the address confirmed, the hold released unconfirmed at
  its deadline, or the verification email sent again.
  """
  @spec email_verification(:verified | :expired | :resent) :: :ok
  def email_verification(outcome) when outcome in [:verified, :expired, :resent] do
    :telemetry.execute([:tymeslot, :booking, :email_verification], %{count: 1}, %{
      outcome: outcome
    })
  end

  @doc """
  Emits `[:tymeslot, :booking_series, :created]` for a series booked, with the
  series' `mode` and, for a recurring one, its `frequency` (`:none` for a
  flexible one or a package). A mode or frequency outside these reads as `:other`: the
  values come from the series as stored, once it has committed.
  """
  @spec series_created(atom(), atom() | nil) :: :ok
  def series_created(mode, frequency) do
    :telemetry.execute([:tymeslot, :booking_series, :created], %{count: 1}, %{
      mode: allowed(mode, [:recurring, :flexible, :package]),
      frequency: allowed(frequency || :none, [:daily, :weekly, :monthly, :none])
    })
  end

  @doc """
  Counts a series of `sessions` sessions, once it counts as booked: one
  `booking_created/2` of kind `:series` for each session, with the `gate` the
  series passed, and one `series_created/2`.
  """
  @spec series_booked(
          %{:mode => atom(), :frequency => atom() | nil, optional(atom()) => term()},
          pos_integer(),
          gate()
        ) :: :ok
  def series_booked(%{mode: mode, frequency: frequency}, sessions, gate) do
    for _session <- 1..sessions//1, do: booking_created(:series, gate)
    series_created(mode, frequency)
  end

  defp allowed(value, values), do: if(value in values, do: value, else: :other)

  @doc """
  Emits `[:tymeslot, :booking, :external_change]` for a booking whose calendar
  event was deleted or modified in the host's calendar.
  """
  @spec external_change(:externally_deleted | :externally_modified) :: :ok
  def external_change(kind) when kind in [:externally_deleted, :externally_modified] do
    :telemetry.execute([:tymeslot, :booking, :external_change], %{count: 1}, %{kind: kind})
  end
end
