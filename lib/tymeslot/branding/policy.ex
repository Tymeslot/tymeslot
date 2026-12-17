defmodule Tymeslot.Branding.Policy do
  @moduledoc """
  Decides which users' outgoing material carries "Tymeslot" branding, on an
  instance that has branding switched on (`Tymeslot.Branding`).

  Configured via `config :tymeslot, :branding_policy, MyPolicy`; the default,
  `Tymeslot.Branding.NoBranding`, brands nobody.
  """

  @callback should_show_branding?(user_id :: pos_integer()) :: boolean()
end
