defmodule Tymeslot.Integrations.Calendar.EventJobQueries do
  @moduledoc """
  The unfinished jobs that name a cached event, by its uid or by the id of its
  row, moved along when the event is cached under another uid or its row is
  merged into another (`FormerUidQueries`). A job left with the old name would
  find no event when it runs, and end without its delete or its email.

  A running job has read its args already, but reads them again if it is retried,
  so it is moved too. The email jobs that carry all they say, as an invitation
  does, name no integration and are left alone: their uid is the one the guest's
  calendar holds.
  """

  import Ecto.Query

  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Meetings.AttendeeNotifications.Worker, as: GuestUpdateWorker
  alias Tymeslot.Repo
  alias Tymeslot.Workers.CalendarEventDeleteWorker
  alias Tymeslot.Workers.ColourWriteBackWorker
  alias Tymeslot.Workers.EmailWorker

  @unfinished Enum.map(Job.unique_states(:incomplete), &Atom.to_string/1)

  @guest_update %{"kind" => "provider_calendar_event", "action" => "update"}

  @doc "The uids unfinished jobs name events of the integration by, for `rekey/3`."
  @spec event_uids(pos_integer()) :: [String.t()]
  def event_uids(integration_id) do
    Enum.flat_map(naming_by_uid(), fn {worker, integration_key, uid_key} ->
      worker
      |> unfinished(%{integration_key => integration_id})
      |> where([j], not is_nil(fragment("?->>?", j.args, ^uid_key)))
      |> select([j], fragment("?->>?", j.args, ^uid_key))
      |> Repo.all()
    end)
  end

  @doc """
  Has the unfinished jobs for the event `from_uid` of the integration name it by
  `to_uid`, the uid it is cached under now.
  """
  @spec rekey(pos_integer(), String.t(), String.t()) :: :ok
  def rekey(integration_id, from_uid, to_uid) do
    for {worker, integration_key, uid_key} <- naming_by_uid() do
      worker
      |> unfinished(%{integration_key => integration_id, uid_key => from_uid})
      |> put_arg(uid_key, to_uid)
    end

    :ok
  end

  @doc """
  Has the guest update waiting for each cached row of `merged` sent for the row
  it is merged into, given by their ids. An update waiting for that row already
  tells the guests of everything, so the other is dropped.
  """
  @spec hand_over(%{pos_integer() => pos_integer()}) :: :ok
  def hand_over(merged) do
    ids = merged |> Map.keys() |> Enum.map(&Integer.to_string/1)

    GuestUpdateWorker
    |> unfinished(@guest_update)
    |> where([j], fragment("?->>'event_id' = ANY(?)", j.args, ^ids))
    |> select([j], fragment("(?->>'event_id')::bigint", j.args))
    |> distinct(true)
    |> Repo.all()
    |> Enum.each(&hand_over(&1, merged[&1]))
  end

  defp hand_over(from_id, to_id) do
    own = where(guest_updates(to_id), [j], j.state in ~w(available scheduled))
    former = guest_updates(from_id)

    # One already running is left to finish.
    if Repo.exists?(own),
      do: Repo.delete_all(where(former, [j], j.state in ~w(available scheduled retryable)))

    put_arg(former, "event_id", to_id)
  end

  # Each worker whose jobs name an event by uid, with the args that hold its
  # integration and its uid.
  defp naming_by_uid do
    [
      {CalendarEventDeleteWorker, "calendar_integration_id", "uid"},
      {MembershipWorker, "calendar_integration_id", "uid"},
      {ColourWriteBackWorker, "integration_id", "uid"},
      {EmailWorker, "integration_id", "event_uid"}
    ]
  end

  defp guest_updates(row_id),
    do: unfinished(GuestUpdateWorker, Map.put(@guest_update, "event_id", row_id))

  defp unfinished(worker, args) do
    Job
    |> where([j], j.worker == ^Worker.to_string(worker))
    |> where([j], j.state in @unfinished)
    |> where([j], fragment("? @> ?::jsonb", j.args, type(^args, :map)))
  end

  defp put_arg(jobs, key, value) do
    jobs
    |> update([j], set: [args: fragment("? || ?::jsonb", j.args, type(^%{key => value}, :map))])
    |> Repo.update_all([])
  end
end
