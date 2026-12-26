defmodule Tymeslot.Test.UnreadableCalendarEmails do
  @moduledoc """
  The emails telling a host that a calendar which cannot be read closes their
  booking page (`Tymeslot.Integrations.Calendar.ReadRefusal`), for the tests of
  each provider's sync that schedules them.
  """

  import Ecto.Query
  import Mox, only: [stub: 3]

  alias Ecto.Changeset
  alias Oban.Testing
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @doc "The jobs of the emails about `integration`, still to go out or sent."
  @spec unreadable_emails(map()) :: [Oban.Job.t()]
  def unreadable_emails(integration) do
    args = %{
      "action" => "send_calendar_unreadable_notification",
      "integration_id" => integration.id
    }

    Repo.all(
      from(j in Oban.Job,
        where: j.worker == ^inspect(EmailWorker) and j.state in ~w(scheduled available completed),
        where: fragment("? @> ?", j.args, ^args),
        order_by: j.id
      )
    )
  end

  @doc """
  Runs the email's job, leaves it in the state the queue would, and sends the
  test `{:unreadable_calendar, calendar}` with the calendar the email is about.
  """
  @spec deliver(Oban.Job.t()) :: :ok | {:discard, String.t()} | {:error, term()}
  def deliver(email) do
    test_pid = self()

    stub(EmailServiceMock, :send_calendar_unreadable_notification, fn _to, _about, calendar ->
      send(test_pid, {:unreadable_calendar, calendar})
      {:ok, "sent"}
    end)

    result = Testing.perform_job(EmailWorker, email.args, repo: Repo)
    state = if result == :ok, do: "completed", else: "discarded"
    email |> Changeset.change(state: state) |> Repo.update!()
    result
  end

  @doc "Makes the email's job a day old, past the scheduler's one a day."
  @spec a_day_passes(Oban.Job.t()) :: Oban.Job.t()
  def a_day_passes(email) do
    email
    |> Repo.reload!()
    |> Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -25, :hour))
    |> Repo.update!()
  end
end
