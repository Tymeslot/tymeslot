defmodule Tymeslot.Integrations.Calendar.ColourOverrideQueries do
  @moduledoc """
  Data access for `event_colour_overrides`. All `Repo` calls for the durable
  per-event colour override live here (RepoCallBoundary).
  """
  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Repo

  @replace_on_conflict [:colour, :updated_at]
  @meeting_conflict_target {:unsafe_fragment,
                            "(user_id, meeting_id) WHERE meeting_id IS NOT NULL"}
  @external_conflict_target {:unsafe_fragment,
                             "(user_id, calendar_integration_id, provider_uid) WHERE provider_uid IS NOT NULL"}

  @spec set_external(integer(), integer(), String.t(), String.t()) ::
          {:ok, ColourOverride.t()} | {:error, Ecto.Changeset.t()}
  def set_external(user_id, integration_id, uid, colour) do
    attrs = %{
      user_id: user_id,
      calendar_integration_id: integration_id,
      provider_uid: uid,
      colour: colour
    }

    upsert(attrs, @external_conflict_target)
  end

  @spec set_meeting(integer(), Ecto.UUID.t(), String.t()) ::
          {:ok, ColourOverride.t()} | {:error, Ecto.Changeset.t()}
  def set_meeting(user_id, meeting_id, colour) do
    attrs = %{user_id: user_id, meeting_id: meeting_id, colour: colour}

    upsert(attrs, @meeting_conflict_target)
  end

  @spec clear_external(integer(), integer(), String.t()) :: :ok
  def clear_external(user_id, integration_id, uid) do
    Repo.delete_all(external_match(ColourOverride, {user_id, integration_id, uid}))
    :ok
  end

  @doc """
  Records that `user_id` cleared the colour of the event `uid` of
  `integration_id`: an override with a `nil` colour, which paints the event
  without one even while the host calendar still carries the old colour.
  """
  @spec mark_external_cleared(integer(), integer(), String.t()) :: :ok
  def mark_external_cleared(user_id, integration_id, uid) do
    now = NaiveDateTime.utc_now(:second)

    Repo.insert_all(
      ColourOverride,
      [
        %{
          user_id: user_id,
          calendar_integration_id: integration_id,
          provider_uid: uid,
          colour: nil,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: {:replace, @replace_on_conflict},
      conflict_target: @external_conflict_target
    )

    :ok
  end

  @doc """
  Deletes `user_id`'s cleared override on the event `uid` of
  `integration_id` (`mark_external_cleared/3`), leaving one that holds a
  colour in place. Returns whether a cleared override was deleted.
  """
  @spec delete_external_cleared(integer(), integer(), String.t()) :: boolean()
  def delete_external_cleared(user_id, integration_id, uid) do
    {count, _rows} =
      ColourOverride
      |> external_match({user_id, integration_id, uid})
      |> where([o], is_nil(o.colour))
      |> Repo.delete_all()

    count > 0
  end

  @doc """
  The colour of `user_id`'s override on the event `uid` of `integration_id`,
  or nil when there is none or it was cleared.
  """
  @spec external_colour(integer(), integer(), String.t()) :: String.t() | nil
  def external_colour(user_id, integration_id, uid) do
    ColourOverride
    |> external_match({user_id, integration_id, uid})
    |> select([o], o.colour)
    |> Repo.one()
  end

  @spec clear_meeting(integer(), Ecto.UUID.t()) :: :ok
  def clear_meeting(user_id, meeting_id) do
    Repo.delete_all(meeting_match(ColourOverride, {user_id, meeting_id}))
    :ok
  end

  @doc """
  Moves each of `user_id`'s external overrides named by `moves` from one
  event to another, in one transaction: an override on `from` (an
  `{integration_id, uid}` pair) is put on `to`, or deleted when `to` is
  `nil`. Every override on a `from` is taken off first, so moves that chain
  (one event's key becoming another's) do not overwrite each other. Returns
  the number of overrides moved or deleted.
  """
  @spec move_external(integer(), [{{integer(), String.t()}, {integer(), String.t()} | nil}]) ::
          non_neg_integer()
  def move_external(_user_id, []), do: 0

  def move_external(user_id, moves) do
    targets = Map.new(moves)
    now = NaiveDateTime.utc_now(:second)

    {:ok, count} =
      Repo.transaction(fn ->
        found =
          moves
          |> Enum.map(&elem(&1, 0))
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Enum.flat_map(fn {integration_id, uids} ->
            Repo.all(
              from(o in ColourOverride,
                where:
                  o.user_id == ^user_id and o.calendar_integration_id == ^integration_id and
                    o.provider_uid in ^uids
              )
            )
          end)

        Repo.delete_all(from(o in ColourOverride, where: o.id in ^Enum.map(found, & &1.id)))

        moved =
          found
          |> Enum.map(&{Map.fetch!(targets, {&1.calendar_integration_id, &1.provider_uid}), &1})
          |> Enum.reject(fn {to, _override} -> is_nil(to) end)
          |> Enum.uniq_by(fn {to, _override} -> to end)
          |> Enum.map(fn {{integration_id, uid}, override} ->
            %{
              user_id: user_id,
              calendar_integration_id: integration_id,
              provider_uid: uid,
              colour: override.colour,
              inserted_at: now,
              updated_at: now
            }
          end)

        Repo.insert_all(ColourOverride, moved,
          on_conflict: {:replace, @replace_on_conflict},
          conflict_target: @external_conflict_target
        )

        length(found)
      end)

    count
  end

  @doc """
  Copies `user_id`'s external override on `from` (an `{integration_id, uid}`
  pair), a cleared one included, onto `to`, leaving `from`'s in place.
  Returns the number of overrides copied: 0 when `from` has none.
  """
  @spec copy_external(integer(), {integer(), String.t()}, {integer(), String.t()}) ::
          non_neg_integer()
  def copy_external(user_id, {from_integration_id, from_uid}, {to_integration_id, to_uid}) do
    now = NaiveDateTime.utc_now(:second)

    copies =
      ColourOverride
      |> external_match({user_id, from_integration_id, from_uid})
      |> Repo.all()
      |> Enum.map(
        &%{
          user_id: user_id,
          calendar_integration_id: to_integration_id,
          provider_uid: to_uid,
          colour: &1.colour,
          inserted_at: now,
          updated_at: now
        }
      )

    {count, _rows} =
      Repo.insert_all(ColourOverride, copies,
        on_conflict: {:replace, @replace_on_conflict},
        conflict_target: @external_conflict_target
      )

    count
  end

  @doc """
  All of a user's overrides as a lookup map: `{:meeting, id} => colour` and
  `{:external, integration_id, uid} => colour`, where a cleared external
  override's colour is `nil`.
  """
  @spec for_user(integer()) :: %{optional(tuple()) => String.t() | nil}
  def for_user(user_id) do
    from(o in ColourOverride, where: o.user_id == ^user_id)
    |> Repo.all()
    |> Map.new(&override_entry/1)
  end

  defp override_entry(%ColourOverride{meeting_id: meeting_id} = override)
       when is_binary(meeting_id),
       do: {{:meeting, meeting_id}, override.colour}

  defp override_entry(%ColourOverride{} = override),
    do: {{:external, override.calendar_integration_id, override.provider_uid}, override.colour}

  defp external_match(query, {user_id, integration_id, uid}) do
    from o in query,
      where:
        o.user_id == ^user_id and o.calendar_integration_id == ^integration_id and
          o.provider_uid == ^uid
  end

  defp meeting_match(query, {user_id, meeting_id}) do
    from o in query, where: o.user_id == ^user_id and o.meeting_id == ^meeting_id
  end

  defp upsert(attrs, conflict_target) do
    %ColourOverride{}
    |> ColourOverride.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace, @replace_on_conflict},
      conflict_target: conflict_target,
      returning: true
    )
  end
end
