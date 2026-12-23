defmodule Tymeslot.MeetingTypes.AddressRepairQueries do
  @moduledoc """
  The reads `Tymeslot.MeetingTypes.AddressRepair` walks every host's meeting
  types with.
  """

  import Ecto.Query

  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo

  @doc """
  Up to `limit` ids, above `after_id` and in ascending order, of the users
  with more than one meeting type.
  """
  @spec user_ids_with_several(integer(), pos_integer()) :: [integer()]
  def user_ids_with_several(after_id, limit) do
    Repo.all(
      from(mt in MeetingTypeSchema,
        where: mt.user_id > ^after_id,
        group_by: mt.user_id,
        having: count(mt.id) > 1,
        order_by: mt.user_id,
        limit: ^limit,
        select: mt.user_id
      )
    )
  end

  @doc "What the address of each meeting type of `user_ids` comes from."
  @spec list_address_sources([integer()]) :: [
          %{user_id: integer(), name: String.t(), slug: String.t() | nil}
        ]
  def list_address_sources(user_ids) do
    Repo.all(
      from(mt in MeetingTypeSchema,
        where: mt.user_id in ^user_ids,
        select: map(mt, [:user_id, :name, :slug])
      )
    )
  end
end
