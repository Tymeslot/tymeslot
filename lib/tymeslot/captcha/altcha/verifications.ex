defmodule Tymeslot.Captcha.Altcha.Verifications do
  @moduledoc """
  The bounded task supervisor ALTCHA verifications derive under, so a flood of
  payloads cannot hold more Argon2id memory at once than
  `Tymeslot.Captcha.Altcha.max_concurrent_verifications/0` derivations take
  (see *Capacity* in `Tymeslot.Captcha.Altcha`).
  """

  alias Tymeslot.Captcha.Altcha

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg) do
    Supervisor.child_spec(
      {Task.Supervisor, name: __MODULE__, max_children: Altcha.max_concurrent_verifications()},
      id: __MODULE__
    )
  end
end
