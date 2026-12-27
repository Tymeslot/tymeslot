defmodule Tymeslot.Meetings.CalendarEventStandingQueries do
  @moduledoc """
  Queries for what is known of the calendar event a meeting carries: that
  Tymeslot deleted it, that it has been seen to stand, and that the host has
  been told it is gone.

  Each is recorded as the identifier of the event it is about, so it says
  nothing of the next one the meeting is given
  (`Tymeslot.Meetings.CalendarEventMapping`).
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Repo

  @doc """
  Sets the identifier of the event Tymeslot deleted for the meeting, while the
  meeting still carries the event it was read with.
  """
  @spec put_deleted(Meeting.t(), String.t() | nil) :: :ok
  def put_deleted(%Meeting{} = meeting, identifier),
    do: update_as_read(meeting, deleted_calendar_event_id: identifier)

  @doc """
  Records that the event `identifier` names, the meeting's own, was written to
  its calendar, while the meeting still carries the event it was read with. The
  write also brings back one Tymeslot had deleted.
  """
  @spec put_seen(Meeting.t(), String.t() | nil) :: :ok
  def put_seen(%Meeting{} = meeting, identifier),
    do: update_as_read(meeting, standing(identifier))

  @doc """
  As `put_seen/2`, for an event a read of `integration` found. One Tymeslot has
  deleted stays deleted: the read may have come first. Nothing is recorded of an
  account the integration is connected to no more (`in_account_read/2`).
  """
  @spec put_seen_by_read(CalendarIntegrationSchema.t(), Meeting.t(), String.t() | nil) :: :ok
  def put_seen_by_read(integration, %Meeting{} = meeting, identifier) do
    in_account_read(integration, fn ->
      Meeting
      |> where([m], fragment("? IS DISTINCT FROM ?", m.deleted_calendar_event_id, ^identifier))
      |> update_as_read(meeting, standing(identifier))
    end)
  end

  defp standing(identifier) do
    [
      seen_calendar_event_id: identifier,
      deleted_calendar_event_id: nil,
      missing_event_notice: nil
    ]
  end

  defp update_as_read(query \\ Meeting, meeting, changes) do
    query
    |> where([m], m.id == ^meeting.id)
    |> where(
      [m],
      fragment("? IS NOT DISTINCT FROM ?", m.provider_event_id, ^meeting.provider_event_id)
    )
    |> where([m], fragment("? IS NOT DISTINCT FROM ?", m.calendar_uid, ^meeting.calendar_uid))
    |> Repo.update_all(set: changes)

    :ok
  end

  @doc """
  `put_seen/2` for the meetings of the integration that were taken to have no
  event, deleted or missing, and carry one of `identifiers`.
  """
  @spec put_seen_again(integer(), [String.t()]) :: :ok
  def put_seen_again(calendar_integration_id, identifiers) do
    Meeting
    |> where([m], m.calendar_integration_id == ^calendar_integration_id)
    |> where(
      [m],
      not is_nil(m.deleted_calendar_event_id) or not is_nil(m.missing_event_notice)
    )
    |> where(
      [m],
      fragment("COALESCE(NULLIF(?, ''), ?)", m.provider_event_id, m.calendar_uid) in ^identifiers
    )
    |> update([m],
      set: [
        seen_calendar_event_id:
          fragment("COALESCE(NULLIF(?, ''), ?)", m.provider_event_id, m.calendar_uid),
        deleted_calendar_event_id: nil,
        missing_event_notice: nil
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc """
  Records, for the meetings of `integration` that carry one of the provider
  events `event_ids`, that a read of their calendar found it. One Tymeslot has
  deleted stays deleted: the read may have come first. Nothing is recorded of an
  account the integration is connected to no more (`in_account_read/2`).
  """
  @spec put_found(CalendarIntegrationSchema.t(), [String.t()]) :: :ok
  def put_found(_integration, []), do: :ok

  def put_found(integration, event_ids) do
    in_account_read(integration, fn ->
      Meeting
      |> where([m], m.calendar_integration_id == ^integration.id)
      |> where([m], m.provider_event_id in ^event_ids)
      |> where(
        [m],
        fragment("? IS DISTINCT FROM ?", m.seen_calendar_event_id, m.provider_event_id)
      )
      |> where(
        [m],
        fragment("? IS DISTINCT FROM ?", m.deleted_calendar_event_id, m.provider_event_id)
      )
      |> update([m], set: [seen_calendar_event_id: m.provider_event_id])
      |> Repo.update_all([])
    end)
  end

  # Runs `fun` while the integration is connected to the account `integration`
  # was read with. A read can end after its host has connected another account:
  # what it found stands in the old one, and recorded after `forget_seen/1`, the
  # new one's lack of it would be taken for a deletion. The share lock makes the
  # check hold until the record is written, as a reconnect updates the row.
  defp in_account_read(%CalendarIntegrationSchema{id: id, provider_account_id: account_id}, fun) do
    same_account =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        where:
          fragment("? IS NOT DISTINCT FROM ?", ci.provider_account_id, type(^account_id, :string)),
        select: ci.id,
        lock: "FOR SHARE"
      )

    {:ok, _result} = Repo.transaction(fn -> if Repo.one(same_account), do: fun.() end)
    :ok
  end

  @doc """
  Forgets which events of the integration's meetings were seen to stand.
  """
  @spec forget_seen(integer()) :: :ok
  def forget_seen(calendar_integration_id) do
    Meeting
    |> where([m], m.calendar_integration_id == ^calendar_integration_id)
    |> where([m], not is_nil(m.seen_calendar_event_id))
    |> Repo.update_all(set: [seen_calendar_event_id: nil])

    :ok
  end

  @doc """
  Records `notice` as what the meeting's host is told is missing. `false` when
  it was recorded already, so of two callers only one tells the host.
  """
  @spec claim_missing_notice(Meeting.t(), String.t()) :: boolean()
  def claim_missing_notice(%Meeting{id: id}, notice) do
    {count, _rows} =
      Meeting
      |> where([m], m.id == ^id)
      |> where([m], fragment("? IS DISTINCT FROM ?", m.missing_event_notice, ^notice))
      |> Repo.update_all(set: [missing_event_notice: notice])

    count == 1
  end

  @doc "Forgets what the meeting's host was told is missing."
  @spec clear_missing_notice(Meeting.t()) :: :ok
  def clear_missing_notice(%Meeting{id: id}) do
    Meeting
    |> where([m], m.id == ^id)
    |> Repo.update_all(set: [missing_event_notice: nil])

    :ok
  end
end
