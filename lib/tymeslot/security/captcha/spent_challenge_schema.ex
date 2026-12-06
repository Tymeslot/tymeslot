defmodule Tymeslot.Security.Captcha.SpentChallengeSchema do
  @moduledoc """
  A solved ALTCHA challenge, keyed on the signature our server produced for it.

  A row means the challenge has been accepted once; the primary key makes a
  second acceptance impossible across processes and nodes. Rows are purged
  after `expires_at`, since an expired challenge is rejected on its own.
  """

  use Ecto.Schema

  @primary_key {:signature, :string, autogenerate: false}
  schema "altcha_spent_challenges" do
    field :expires_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
