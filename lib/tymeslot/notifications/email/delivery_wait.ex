defmodule Tymeslot.Notifications.Email.DeliveryWait do
  @moduledoc """
  The delivery failures an email job waits out by snoozing, spending no
  attempt. `Tymeslot.Notifications.Email.DeliveryOutcome` says what each means.

  Kept apart from it, and depending on nothing, so that
  `Tymeslot.Workers.EmailWorker` can import the guard at compile time without
  recompiling whenever one of that module's own dependencies changes.
  """

  @waits [:circuit_open, :oauth_client_rejected, :rate_limited, :no_free_slot]

  @type t :: unquote(@waits |> Enum.reverse() |> Enum.reduce(&{:|, [], [&1, &2]}))

  @doc "Whether `reason` is a `t:t/0`."
  defguard is_wait(reason) when reason in @waits

  @doc "Every wait, in order of precedence when the copies of one job meet several."
  @spec all() :: [t()]
  def all, do: @waits
end
