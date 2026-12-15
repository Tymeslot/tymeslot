defmodule TymeslotWeb.Helpers.PaymentsAccessMessage do
  @moduledoc """
  Tells a host why they may not use meeting payments, from the reason
  `Tymeslot.Features.check_access/2` refused `:meeting_payments` with: their
  plan, the operator having payments switched off, or a check that could not
  be made. Only the first is something an upgrade changes.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  @doc """
  The message for `reason`; nil for anything that is not a refusal, such as
  `:stripe_required`, where the host may go on to connect an account.
  """
  @spec for_reason(term()) :: String.t() | nil
  def for_reason(:feature_disabled), do: switched_off()

  def for_reason(:meeting_payments_disabled), do: switched_off()

  def for_reason(:insufficient_plan),
    do: dgettext("dashboard_payments", "Meeting payments require an upgraded plan.")

  def for_reason(:feature_access_checker_failed),
    do:
      dgettext(
        "dashboard_payments",
        "Unable to verify subscription status. Please try again."
      )

  def for_reason(_reason), do: nil

  @doc """
  The message for meeting payments switched off for the whole deployment.
  """
  @spec switched_off() :: String.t()
  def switched_off,
    do: dgettext("dashboard_payments", "Meeting payments are not enabled for this account.")
end
