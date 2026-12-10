defmodule Tymeslot.Security.SendingBudget.ChargedRecipientSchema do
  @moduledoc """
  An address an account has been charged to email
  (`Tymeslot.Security.SendingBudget`), kept as the SHA-256 hash of its
  trimmed, lower-cased form, so the table says whether an address was
  charged and never which addresses were.
  """
  use Ecto.Schema

  alias Tymeslot.Auth.UserSchema

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          address_hash: binary() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "sending_budget_recipients" do
    field(:address_hash, :binary)

    belongs_to(:user, UserSchema)

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
