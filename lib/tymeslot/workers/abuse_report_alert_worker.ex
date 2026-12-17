defmodule Tymeslot.Workers.AbuseReportAlertWorker do
  @moduledoc """
  Sends the abuse reports stored within the hour after the last alert, in
  one alert, once that hour is over (`Tymeslot.AbuseReports.Alerting`).
  One job for the whole instance: while it waits, later reports queue
  nothing more, and one stored while it runs queues the next. An alert that
  fails is returned as the job's error, so Oban retries it with the reports
  still unsent; `Alerting` also queues it at once when the alert it sends
  for a newly stored report fails.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :suspended]]

  alias Tymeslot.AbuseReports

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: AbuseReports.send_unsent_alerts()

  @doc "Queues the alert for `at`, unless one is already waiting."
  @spec schedule(DateTime.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(%DateTime{} = at), do: %{} |> new(scheduled_at: at) |> Oban.insert()
end
