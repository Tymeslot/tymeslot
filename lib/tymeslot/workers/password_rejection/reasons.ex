defmodule Tymeslot.Workers.PasswordRejection.Reasons do
  @moduledoc """
  The answers of a password calendar's server that
  `Tymeslot.Workers.PasswordRejection` takes for a rejection of the stored
  credentials, as a guard.

  Kept apart from it, and depending on nothing, so that the sync workers can
  import the guard at compile time without recompiling whenever one of that
  module's own dependencies changes.
  """

  @doc "Whether `reason` is a server rejecting the stored credentials."
  defguard is_rejection(reason) when reason in [:unauthorized, :forbidden]
end
