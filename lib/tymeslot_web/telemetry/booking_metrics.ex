defmodule TymeslotWeb.Telemetry.BookingMetrics do
  @moduledoc """
  Bookings made, moved and cancelled, whichever path made the change, and the
  steps on the way: submissions of the booking form, the host's answers to
  booking requests, email verification, meetings the host makes themselves,
  guest answers, and changes made in the host's calendar. Also the
  dashboard's meetings list, whose events the host triggers.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      lifecycle() ++ submissions() ++ requests() ++ host_made() ++ dashboard(),
      "bookings"
    )
  end

  defp lifecycle do
    [
      counter("tymeslot.booking.created.count",
        tags: [:kind, :gate],
        description:
          "Bookings made, by what they are (one-to-one, group seat or series) and what held them back first (payment, approval, email verification or nothing)"
      ),
      counter("tymeslot.booking.cancelled.count",
        tags: [:by],
        description:
          "Cancellations by the host, by the booker or by deleting the calendar event. A group meeting counts once per seat, as bookings made do"
      ),
      counter("tymeslot.booking.rescheduled.count",
        tags: [:by],
        description: "Moves by the booker or by the host"
      ),
      counter("tymeslot.booking_series.created.count",
        tags: [:mode, :frequency],
        description: "Series booked, by mode and how often they repeat"
      ),
      counter("tymeslot.booking.external_change.count",
        tags: [:kind],
        description:
          "Bookings whose event was deleted or changed in the host's own calendar, which cancels the booking or warns the host"
      )
    ]
  end

  defp submissions do
    [
      summary("tymeslot.booking.submit.stop.duration",
        tags: [:submission],
        unit: {:native, :millisecond},
        description:
          "How long the booker waits for the booking form to be processed, by what it asked for: a new booking, a series or a reschedule"
      ),
      counter("tymeslot.booking.submit.stop.count",
        tags: [:submission, :outcome],
        description:
          "Booking form submissions that reached the booking rules, by what they asked for (a new booking, a series or a reschedule) and how they ended"
      ),
      counter("tymeslot.booking.submit_refused.count",
        event_name: "tymeslot.booking.submit.stop",
        keep: &refused?/1,
        tags: [:reason],
        description: "Submissions that were not accepted, by the reason the booker was given"
      ),
      counter("tymeslot.booking.submission_blocked.count",
        tags: [:reason],
        description:
          "Booking form submissions stopped before the booking rules: spam traps, form errors, rate limits and bot checks"
      )
    ]
  end

  defp requests do
    [
      counter("tymeslot.booking.request_answered.count",
        tags: [:outcome],
        description: "Booking requests the host approved, declined or left until they expired"
      ),
      counter("tymeslot.booking.request_withdrawn.count",
        tags: [:by],
        description:
          "Booking requests taken back before an answer: by the booker, by deleting the tentative event from the host's calendar, or by the host cancelling the series"
      ),
      counter("tymeslot.booking.email_verification.count",
        tags: [:outcome],
        description:
          "Bookings held for the booker's email address: confirmed, expired or the email sent again"
      )
    ]
  end

  defp host_made do
    [
      counter("tymeslot.meeting.created_by_host.count",
        tags: [:via],
        description:
          "Meetings the host made without a booker: on the calendar, from a poll or as a planned session"
      ),
      counter("tymeslot.guest.rsvp.count",
        tags: [:response, :result],
        description: "Guests answering their invitation, and whether the answer was taken"
      )
    ]
  end

  defp dashboard do
    [
      counter("tymeslot.dashboard.meetings.filter.count",
        tags: [:filter],
        description: "Times the host switched the meetings list to another filter"
      ),
      counter("tymeslot.dashboard.meetings.load.stop.count",
        tags: [:filter],
        description: "Loads of the host's meetings list"
      ),
      counter("tymeslot.dashboard.meetings.load.error.count",
        tags: [:filter],
        description: "Loads of the host's meetings list that failed"
      ),
      counter("tymeslot.dashboard.meetings.load_more.stop.count",
        tags: [:filter],
        description: "Times the host loaded more of their meetings list"
      ),
      counter("tymeslot.dashboard.meetings.load_more.error.count",
        tags: [:filter],
        description: "Loads of more meetings that failed"
      ),
      counter("tymeslot.dashboard.meetings.cancel.open.count",
        description: "Times the host opened the cancel dialog of a meeting"
      ),
      counter("tymeslot.dashboard.meetings.cancel.validation_failed.count",
        description: "Cancellations the host sent that were malformed"
      ),
      counter("tymeslot.dashboard.meetings.cancel.blocked.count",
        description: "Cancellations the host asked for that the rules refused"
      ),
      counter("tymeslot.dashboard.meetings.cancel.confirm.count",
        tags: [:result],
        description: "Cancellations the host confirmed, and whether they went through"
      ),
      counter("tymeslot.dashboard.meetings.reschedule.open.count",
        description: "Times the host opened the reschedule dialog of a meeting"
      ),
      counter("tymeslot.dashboard.meetings.reschedule.blocked.count",
        description: "Times the host asked to reschedule a meeting the rules do not allow to move"
      ),
      counter("tymeslot.dashboard.meetings.reschedule.confirm.count",
        tags: [:result],
        description: "Reschedule requests the host sent, and whether they were sent"
      ),
      counter("tymeslot.dashboard.meetings.calendar_move.open.count",
        tags: [:result],
        description: "Times the host opened the move of a meeting to its calendar time"
      ),
      counter("tymeslot.dashboard.meetings.calendar_move.confirm.count",
        tags: [:result],
        description: "Moves of a meeting to its calendar time the host confirmed"
      )
    ]
  end

  defp refused?(%{reason: reason}), do: reason != :none
end
