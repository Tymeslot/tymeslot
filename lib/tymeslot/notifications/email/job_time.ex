defmodule Tymeslot.Notifications.Email.JobTime do
  @moduledoc """
  When the event an email reports happened, for an email whose job is queued
  together with that event.

  Such a job's `inserted_at` is the moment of the event, and neither a retry
  nor a snooze moves it, so the email names that moment however long the job
  waited to be sent.
  """

  alias Tymeslot.Clock

  @doc "When `job` was queued; now, for a handler run without a stored job."
  @spec queued_at(Oban.Job.t() | nil) :: DateTime.t()
  def queued_at(%Oban.Job{inserted_at: %DateTime{} = inserted_at}), do: inserted_at
  def queued_at(_unsaved_job), do: Clock.utc_now()
end
