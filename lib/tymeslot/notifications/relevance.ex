defmodule Tymeslot.Notifications.Relevance do
  @moduledoc """
  When each time-bound notification stops mattering.

  Some notifications are owed however late they run: they record that
  somebody acted. Others serve only until a moment (a reminder before the
  meeting, a nudge before an approval deadline, a confirmation or a
  cancellation while the meeting's time is not over, word that a request
  expired), and delivered after it they are noise. A sweep catching up on old
  rows, a restored backup or a long outage would otherwise send them all at
  once.

  The moment travels with the job as `"relevant_until"`: email jobs are
  checked by `Tymeslot.Notifications.EmailActions.relevant?/2` when they run. A
  moment that can move while the job waits is read from the meeting as the
  email's handler runs instead. Slack and Telegram messages are checked twice:
  as they are fanned out (`Tymeslot.Notifications.ChannelFanout`), for a sweep
  or a delayed automation job reaching the fan-out late, and before each send
  (`Tymeslot.Workers.ChatMessageJob`), for a message that waited out an outage.
  The second check also asks whether the news still holds (`stands?/2`).
  Webhooks are never checked: they keep an integration in step with the
  meeting's state, and a late one is still the truth. `nil` means owed however
  late.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Notifications.EventTypes

  # News of a request that lapsed is announced at its deadline, which can fall
  # on or after the meeting's start, so the start alone cannot bound it. The
  # grace past the deadline covers any realistic delay in a sweep or a mail
  # queue.
  @late_news_grace_seconds 7 * 86_400

  @created EventTypes.to_event_type(:meeting_created)
  @rescheduled EventTypes.to_event_type(:meeting_rescheduled)
  @requested EventTypes.to_event_type(:meeting_requested)
  @series_requested EventTypes.to_event_type(:meeting_series_requested)
  @request_expired EventTypes.to_event_type(:meeting_request_expired)

  @doc "Whether a notification relevant until `moment` is still worth sending at `now`."
  @spec relevant?(DateTime.t() | nil, DateTime.t()) :: boolean()
  def relevant?(moment, now \\ Clock.utc_now())
  def relevant?(nil, %DateTime{}), do: true
  def relevant?(%DateTime{} = moment, %DateTime{} = now), do: DateTime.compare(now, moment) != :gt

  @doc """
  A Slack or Telegram message about `event_type` (its wire name): the request
  the host must answer, for a booking or a whole series, until its approval
  deadline, and word that a booking's request expired, as for its email. Every
  other event is owed. `meeting` is a series event's first session.
  """
  @spec channel_event(String.t(), map()) :: DateTime.t() | nil
  def channel_event(event_type, meeting) when event_type in [@requested, @series_requested],
    do: approval_request(meeting)

  def channel_event(@request_expired, meeting), do: request_expiry(meeting)
  def channel_event(_event_type, _meeting), do: nil

  @doc """
  Whether the news of `event_type` (its wire name) still holds of `meeting` as
  it now stands, for an announcement that had to wait:

    * a booking, while it is confirmed: a cancelled one has had its
      cancellation, and one a move sent back to the host is announced by the
      approval, as a new booking if it never was announced and as a move if
      it was. A chat integration that hears of no moves would miss the
      latter, which `Tymeslot.Workers.ChatMessageJob.still_owed/3` allows
      for. It still holds while its attendee is to pick a new time, since
      what follows is about a booking its readers must know of;
    * a reschedule, until the meeting is over or its time no longer holds;
    * a request, for a booking or a whole series, while the host is still to
      answer it.

  Any other event says how something ended, which stays true.
  """
  @spec stands?(String.t(), map()) :: boolean()
  def stands?(@created, meeting), do: MeetingState.confirmed?(meeting)

  def stands?(@rescheduled, meeting),
    do: not (MeetingState.terminal?(meeting) or MeetingState.slot_void?(meeting))

  def stands?(event_type, meeting) when event_type in [@requested, @series_requested],
    do: MeetingState.awaiting_approval?(meeting)

  def stands?(_event_type, _meeting), do: true

  @doc "A reminder, or anything else about the meeting itself: its start."
  @spec meeting_start(map()) :: DateTime.t() | nil
  def meeting_start(%{start_time: start}), do: start

  @doc """
  An email that a meeting is taking place, with its details or its link: its
  end, since somebody who missed the start can still join.
  """
  @spec meeting_end(map()) :: DateTime.t()
  def meeting_end(%{end_time: end_time}), do: end_time

  @doc """
  The news that a meeting, or a seat on it, is cancelled: the end of its time,
  after which nobody can turn up for it. When the host had asked for a new
  time, the attendee was still to pick one, so it is owed until that request's
  deadline if that is later.
  """
  @spec cancellation(map()) :: DateTime.t()
  def cancellation(meeting) do
    case MeetingState.reschedule_request_deadline(meeting) do
      %DateTime{} = deadline -> Enum.max([deadline, meeting_end(meeting)], DateTime)
      nil -> meeting_end(meeting)
    end
  end

  @doc """
  A reschedule request, asking the attendee to pick a new time: its deadline
  (`MeetingState.reschedule_request_deadline/1`), after which no answer is
  taken. It follows the meeting's start, so its email reads it from the
  meeting when it runs rather than carrying it
  (`Tymeslot.Notifications.Email.RescheduleRequestEmails.check_answerable/1`).
  """
  @spec reschedule_request(map()) :: DateTime.t() | nil
  def reschedule_request(meeting), do: MeetingState.reschedule_request_deadline(meeting)

  @doc """
  The news that a reschedule request lapsed unanswered, to either side: a
  week past the request's deadline.
  """
  @spec reschedule_lapse(map()) :: DateTime.t() | nil
  def reschedule_lapse(meeting) do
    case MeetingState.reschedule_request_deadline(meeting) do
      %DateTime{} = deadline -> after_grace(deadline)
      nil -> nil
    end
  end

  @doc """
  A booking request waiting on the host, or a nudge to answer it: its
  approval deadline, after which the host can no longer answer. `nil` for a
  request with no deadline.
  """
  @spec approval_request(map()) :: DateTime.t() | nil
  def approval_request(%{approval_deadline_at: deadline}), do: deadline

  @doc """
  The news that a booking request expired: the meeting's start, or the grace
  past the approval deadline if that is later. A request made inside its
  approval window has its deadline capped at the start, so it expires as the
  meeting starts and the start alone would drop every such notice; the grace
  keeps it owed while a backlog months old is still dropped.

  `nil` for a booking a reschedule sent back into the gate
  (`first_announced_at` set): its expiry cancels a meeting people were told
  was confirmed, and its original time is not on the row, so that news is
  owed however late.
  """
  @spec request_expiry(map()) :: DateTime.t() | nil
  def request_expiry(%{first_announced_at: nil} = meeting), do: expiry_news_until([meeting])
  def request_expiry(_regated), do: nil

  @doc """
  The news that a series request expired: the start of its last session, or
  the grace past the latest approval deadline if that is later, as for
  `request_expiry/1`. `nil` when any session had been announced as
  confirmed.
  """
  @spec series_expiry([map()]) :: DateTime.t() | nil
  def series_expiry([_first | _rest] = sessions) do
    if Enum.all?(sessions, &is_nil(&1.first_announced_at)),
      do: expiry_news_until(sessions),
      else: nil
  end

  def series_expiry([]), do: nil

  defp expiry_news_until(sessions) do
    graced_deadlines =
      for %{approval_deadline_at: %DateTime{} = deadline} <- sessions, do: after_grace(deadline)

    sessions
    |> Enum.map(& &1.start_time)
    |> Enum.concat(graced_deadlines)
    |> Enum.max(DateTime)
  end

  defp after_grace(deadline), do: DateTime.add(deadline, @late_news_grace_seconds, :second)
end
