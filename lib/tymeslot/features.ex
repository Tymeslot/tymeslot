defmodule Tymeslot.Features do
  @moduledoc """
  Feature access checks for paid and gated functionality.

  Core uses a configurable checker module. SaaS can override this via config.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Features.AccessErrors
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat

  @type access_error :: AccessErrors.t()

  @spec check_access(integer(), atom()) :: :ok | {:error, access_error()}
  def check_access(user_id, feature) when is_integer(user_id) and is_atom(feature) do
    module =
      AppEnv.get_env(
        :tymeslot,
        :feature_access_checker,
        Tymeslot.Features.DefaultAccessChecker
      )

    # Use configured checker (e.g., SaaS subscription checker)
    try do
      case module.check_access(user_id, feature) do
        :ok ->
          :ok

        {:error, :insufficient_plan} = error ->
          error

        {:error, :feature_disabled} = error ->
          error

        {:error, :pro_required} = error ->
          error

        {:error, :stripe_required} = error ->
          error

        {:error, reason} ->
          Logger.warning("Feature access checker returned error",
            user_id: user_id,
            feature: feature,
            reason: LogFormat.reason(reason)
          )

          {:error, :feature_access_checker_failed}

        other ->
          Logger.warning("Feature access checker returned unexpected value",
            user_id: user_id,
            feature: feature,
            result: LogFormat.reason(other)
          )

          {:error, :feature_access_checker_failed}
      end
    rescue
      exception ->
        ErrorTracking.report_error(exception, __STACKTRACE__, %{
          user_id: user_id,
          feature: feature
        })

        {:error, :feature_access_checker_failed}
    end
  end

  def check_access(user_id, feature) do
    Logger.warning("Feature access check received invalid inputs",
      user_id: user_id,
      feature: feature
    )

    {:error, :feature_access_checker_failed}
  end

  @doc """
  Whether the host may see and configure meeting payments.

  `{:error, :stripe_required}` counts as allowed: the plan includes the feature
  and the host simply has not connected a charges-enabled Stripe account yet,
  so the settings must stay reachable for them to connect one. Whether a price
  may actually be *persisted* without a live account is a separate question,
  answered by the meeting-type changeset.

  Every surface that shows or configures payments (the dashboard init hook,
  the integrations hub, the payments controller and the meeting-type form)
  must ask this function rather than decide for itself.
  """
  @spec meeting_payments_allowed?(integer()) :: boolean()
  def meeting_payments_allowed?(user_id), do: meeting_payments_access(user_id) == :ok

  @doc """
  `meeting_payments_allowed?/1` with the reason for a refusal: `:ok` when the
  host may use meeting payments, `{:error, :stripe_required}` included, and
  otherwise the `check_access/2` error, for a caller that tells the host why.
  """
  @spec meeting_payments_access(integer()) :: :ok | {:error, access_error()}
  def meeting_payments_access(user_id) do
    case check_access(user_id, :meeting_payments) do
      {:error, :stripe_required} -> :ok
      result -> result
    end
  end
end
