defmodule TymeslotWeb.Telemetry.AccountMetrics do
  @moduledoc """
  Accounts: sign-up, sign-in, account changes, deletion, onboarding and the
  admin's user management. Failed sign-ins are in `SecurityMetrics`.
  """

  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      sign_in_metrics() ++
        account_change_metrics() ++ onboarding_metrics() ++ admin_metrics() ++ analytics_metrics(),
      "accounts"
    )
  end

  defp sign_in_metrics do
    [
      counter("tymeslot.auth.signed_up.count",
        tags: [:method, :provider],
        description:
          "Accounts created, by how (password, social sign-in or invitation) and provider."
      ),
      counter("tymeslot.auth.invitation_accepted.count",
        tags: [:method],
        description: "Invitations an invitee accepted, by how they chose to sign in."
      ),
      counter("tymeslot.auth.email_verified.count",
        description: "Email addresses verified, by link or by a social provider's word."
      ),
      counter("tymeslot.auth.login_completed.count",
        tags: [:method, :provider],
        description:
          "Sessions started by a sign-in, by method and social provider (none for a password)."
      )
    ]
  end

  defp account_change_metrics do
    [
      counter("tymeslot.auth.password_reset.count",
        tags: [:stage],
        description:
          "Password resets: requested, token invalid or expired, and completed. A request counts for every address within the rate limit, whether or not it has an account."
      ),
      counter("tymeslot.auth.password_changed.count",
        description: "Passwords changed from the account settings."
      ),
      counter("tymeslot.auth.email_change.count",
        tags: [:stage],
        description: "Email changes: requested, verified through the emailed link, and cancelled."
      ),
      counter("tymeslot.auth.account_deletion.count",
        tags: [:stage, :trigger, :reason],
        description:
          "Account deletions by stage (requested, restored, completed), what started them and the exit-feedback reason, when one was given."
      )
    ]
  end

  defp onboarding_metrics do
    [
      counter("tymeslot.onboarding.step.count",
        tags: [:step, :action],
        description: "Onboarding wizard steps shown to a host, and steps they got through."
      ),
      counter("tymeslot.onboarding.completed.count",
        description: "Hosts who completed onboarding."
      ),
      counter("tymeslot.onboarding.link_kept.count",
        tags: [:method],
        description:
          "Hosts who finished onboarding by keeping their booking link, by how they kept it."
      ),
      counter("tymeslot.onboarding.dashboard_setup.count",
        tags: [:item, :action],
        description:
          "Changes to the dashboard setup help: the tour seen, a checklist item ticked or unticked, the checklist dismissed."
      )
    ]
  end

  defp admin_metrics do
    [
      counter("tymeslot.admin.action.count",
        tags: [:action],
        description:
          "Changes an admin or operator made to users: invitations, roles and deletions."
      )
    ]
  end

  defp analytics_metrics do
    [
      counter("tymeslot.analytics.emitted.count",
        tags: [:name],
        description:
          "Product-analytics events emitted, by event name. It counts events the dedicated charts already count, so do not add the two."
      )
    ]
  end
end
