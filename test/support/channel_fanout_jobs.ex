defmodule Tymeslot.Test.ChannelFanoutJobs do
  @moduledoc """
  Runs the jobs that tell the host's webhooks, Telegram and Slack about booking
  events (`Tymeslot.Workers.ChannelFanoutWorker`).

  A booking event queues one such job with the change it announces, and only
  running it schedules the deliveries. A test asserting on `WebhookWorker`,
  `TelegramWorker` or `SlackWorker` jobs calls `run_channel_fanout/0` first.
  """

  import Ecto.Query

  alias Oban.Job
  alias Tymeslot.Repo
  alias Tymeslot.Workers.ChannelFanoutWorker

  @doc """
  Runs every fan-out job waiting, oldest first, and removes it, leaving the
  deliveries it scheduled. Returns what each job returned.
  """
  @spec run_channel_fanout() :: [term()]
  def run_channel_fanout do
    Enum.map(waiting(), fn job ->
      result = ChannelFanoutWorker.perform(job)
      Repo.delete!(job)
      result
    end)
  end

  @doc "The fan-out jobs waiting, oldest first."
  @spec waiting() :: [Job.t()]
  def waiting do
    worker = inspect(ChannelFanoutWorker)

    Repo.all(
      from(j in Job, where: j.worker == ^worker and j.state == "available", order_by: j.id)
    )
  end
end
