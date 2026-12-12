defmodule Tymeslot.Workers.AccountFilesPurgeWorker do
  @moduledoc """
  Retries `Tymeslot.Auth.AccountDeletion.FilePurge.purge/1` for a deleted
  profile when the inline attempt could not remove every file.

  A transient failure (a busy volume, a permission fixed by hand) gets several
  more attempts with Oban's backoff; once they are spent, the operator is
  alerted with the paths to remove by hand.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:profile_id], states: :incomplete]

  alias Tymeslot.Auth.AccountDeletion.FilePurge

  @doc """
  Queues another attempt for a deleted profile. A database failure is
  returned rather than raised: the account is already deleted, and the caller
  alerts the operator instead.
  """
  @spec enqueue(pos_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(profile_id) do
    %{profile_id: profile_id} |> new() |> Oban.insert()
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}} = job) do
    case FilePurge.purge(profile_id) do
      :ok ->
        :ok

      {:error, failures} when job.attempt >= job.max_attempts ->
        FilePurge.report(profile_id, failures)
        {:cancel, "Uploaded files of a deleted account could not be removed"}

      {:error, failures} ->
        {:error, Enum.map(failures, &Map.take(&1, [:files, :reason]))}
    end
  end
end
