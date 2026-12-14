defmodule Tymeslot.Notifications.Email.Handler do
  @moduledoc """
  What every module named as a handler in `Tymeslot.Notifications.EmailActions`
  answers: which of its own discards are an expected end of the email job.

  `Tymeslot.Notifications.EmailHandlers.expected_discard?/1` asks every
  handler module the table names, so a handler cannot be left out of the
  question; one whose discards are all faults answers `false`.
  """

  @doc """
  Whether `reason`, from a discard this module returned, is an expected end
  of the email job rather than a fault
  (see `Tymeslot.Infrastructure.ExpectedJobOutcome`). A reason another
  module defines (`MeetingEmails.with_meeting/3`'s, say) is that module's to
  answer.
  """
  @callback expected_discard?(reason :: term()) :: boolean()
end
