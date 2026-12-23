defmodule Tymeslot.Captcha.SpentChallengeSchema do
  @moduledoc """
  A submitted ALTCHA challenge, keyed on the signature our server produced for it.

  A row means a solution to the challenge, right or wrong, has been checked
  once; the primary key makes a second check impossible across processes and
  nodes. Rows are purged after `expires_at`, since an expired challenge is
  rejected on its own.
  """

  use Ecto.Schema

  @primary_key {:signature, :string, autogenerate: false}
  schema "altcha_spent_challenges" do
    field :expires_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
