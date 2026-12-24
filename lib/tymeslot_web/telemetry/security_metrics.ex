defmodule TymeslotWeb.Telemetry.SecurityMetrics do
  @moduledoc """
  Abuse signals: refused requests, bans, failed sign-ins and captcha results.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      sign_in_metrics() ++ rate_limit_metrics() ++ ban_metrics() ++ captcha_metrics(),
      "security"
    )
  end

  defp sign_in_metrics do
    [
      counter("tymeslot.auth.login_failed.count",
        tags: [:reason],
        description:
          "Refused password sign-ins, by why: unknown address, wrong password, a social-login account, or an unverified address."
      ),
      counter("tymeslot.auth.lockout.count",
        description:
          "Failed sign-ins that reached the throttle on one account and address. Concurrent attempts each count."
      ),
      counter("tymeslot.auth.oauth_completed.count",
        tags: [:provider, :result, :reason],
        description:
          "Social sign-in callbacks by provider and result, with the class of refusal when one failed."
      )
    ]
  end

  defp rate_limit_metrics do
    [
      counter("tymeslot.rate_limit.refused.count",
        tags: [:limit],
        description:
          "Actions refused by a rate limit, by limit. Each refusal counts once, whichever flow reports it. The login_* limits also refuse account changes that re-check the password, not only sign-ins."
      )
    ]
  end

  defp ban_metrics do
    [
      counter("tymeslot.ban.imposed.count",
        tags: [:signal],
        description:
          "Sources banned, by the evidence that earned it: scanner probes, rate-limit refusals or an operator."
      ),
      summary("tymeslot.ban.imposed.duration_ms",
        tags: [:signal],
        description: "How long the bans last, in milliseconds."
      ),
      counter("tymeslot.ban.enforced.count",
        tags: [:surface],
        description: "Requests and socket events refused because their source is banned."
      )
    ]
  end

  defp captcha_metrics do
    [
      counter("tymeslot.captcha.verified.count",
        tags: [:form, :provider, :result],
        description:
          "Bot checks on public forms, by form, provider and result. Skipped means no check ran; unchecked means the captcha service could not be reached and the submission was let through; busy means every verification slot was taken and the visitor was asked to try again."
      )
    ]
  end
end
