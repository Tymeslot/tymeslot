defmodule Tymeslot.AbuseReports do
  @moduledoc """
  Reports from visitors that a host's public page, or a mail it caused, is
  being used for abuse.

  A booking page or poll shows owner-written content to anyone with the link,
  and its emails go out under the instance's sender, so the people who see
  phishing or spam are the ones who can tell the operator about it. Each
  report is stored and raises an `:abuse_report_received` admin alert; a
  report never changes the page by itself, and nothing about it ever reaches
  the page's owner, who may be the one doing the harm.

  Off unless `config :tymeslot, :abuse_reports_enabled` is true (the
  `ABUSE_REPORTS_ENABLED` variable): on an instance whose only host is its
  operator, a report would only reach the person reported. It also stays off
  while admin alerts cannot reach anyone (`:admin_alerts_enabled` and a
  valid `:admin_alert_email`), since the reporter is told the report will be
  looked into. While it is off no page or email offers the link and the form
  is not served.

  A report outlives the account it is about (`AbuseReportSchema`).
  """

  alias Tymeslot.AbuseReports.{AbuseReportQueries, AbuseReportSchema}
  alias Tymeslot.AppEnv
  alias Tymeslot.Captcha
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Meetings
  alias Tymeslot.Polls
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Security.{Honeypot, RateLimiter}
  alias Tymeslot.Utils.UrlBuilder

  # How far back the alert counts earlier reports against the same page.
  @recent_days 30
  # How much of the reporter's text the alert quotes.
  @alert_details_length 500

  @type target_opts :: [poll: String.t() | nil, meeting: String.t() | nil]

  @type submit_error ::
          {:error, :disabled}
          | {:error, :rate_limited, String.t()}
          | {:error, Ecto.Changeset.t()}
          | {:error, Captcha.error()}
          | {:error, :not_found}

  @doc "Whether this instance takes abuse reports: switched on, with an admin alert recipient."
  @spec enabled?() :: boolean()
  def enabled? do
    AppEnv.get_env(:tymeslot, :abuse_reports_enabled, false) == true and
      AdminAlerts.enabled?() and AdminAlerts.valid_email?(AdminAlerts.recipient())
  end

  @doc "Whether reports are on and `username` is a profile's, so its page can be reported."
  @spec reportable?(String.t()) :: boolean()
  def reportable?(username) when is_binary(username),
    do: enabled?() and Profiles.get_profile_by_username(username) != nil

  @doc "The reasons a report can give, in the order the form offers them."
  @spec reasons() :: [AbuseReportSchema.reason()]
  defdelegate reasons, to: AbuseReportSchema

  @doc "The longest details a report may carry, in characters."
  @spec details_max_length() :: pos_integer()
  defdelegate details_max_length, to: AbuseReportSchema

  @doc """
  The address of the form that reports `profile`'s pages, or nil while
  reports are off or the profile has no public address. `opts` names the
  poll (`poll:`, its public token) or meeting (`meeting:`, its uid) the
  report is about, which the form passes back on submit.
  """
  @spec report_url(ProfileSchema.t() | %{username: String.t() | nil} | nil, target_opts()) ::
          String.t() | nil
  def report_url(profile, opts \\ [])

  def report_url(%{username: username}, opts) when is_binary(username) and username != "" do
    if enabled?() do
      UrlBuilder.abuse_report_url(
        username,
        Enum.reject(opts, fn {_key, value} -> value in [nil, ""] end)
      )
    end
  end

  def report_url(_profile, _opts), do: nil

  @doc "An empty report, for the form."
  @spec change(map()) :: Ecto.Changeset.t()
  def change(params \\ %{}), do: AbuseReportSchema.form_changeset(params)

  @doc """
  Records a report against the profile at `username` from the form's
  `params`, and raises an admin alert for it.

  `opts`: `:source`, the client address the per-source rate limit and the
  bot check are keyed on, and the `:poll` and `:meeting` the form was
  opened for. A poll or meeting that is not the profile's is ignored rather
  than refused: the report still stands against the page.

  The checks run cheapest first, so a form the visitor has to correct uses
  up neither the rate limit nor the bot check. A tripped honeypot returns
  `:honeypot`, which the form answers with the same thanks a person sees.
  """
  @spec submit(String.t(), map(), keyword()) ::
          {:ok, AbuseReportSchema.t()} | :honeypot | submit_error()
  def submit(username, params, opts) when is_binary(username) and is_map(params) do
    source = Keyword.fetch!(opts, :source)
    form = AbuseReportSchema.form_changeset(params)

    with :ok <- check_enabled(),
         :ok <- check_honeypot(params),
         :ok <- check_form(form),
         :ok <- RateLimiter.check(:abuse_report, source),
         :ok <- Captcha.verify(:contact, params, %{ip: source, form: "abuse_report"}),
         %ProfileSchema{} = profile <-
           Profiles.get_profile_by_username(username) || {:error, :not_found},
         {:ok, report} <-
           AbuseReportQueries.insert(
             AbuseReportSchema.create_changeset(form, target(profile, opts))
           ) do
      alert(report, profile)
      {:ok, report}
    end
  end

  @doc """
  Deletes the reports made more than `days` days ago, for
  `Tymeslot.Workers.DataRetentionWorker`.
  """
  @spec prune_older_than(pos_integer()) :: {non_neg_integer(), nil}
  def prune_older_than(days) when is_integer(days) and days > 0,
    do: AbuseReportQueries.delete_before(DateTime.add(Clock.utc_now(), -days, :day))

  defp check_enabled, do: if(enabled?(), do: :ok, else: {:error, :disabled})

  defp check_honeypot(params), do: if(Honeypot.tripped?(params), do: :honeypot, else: :ok)

  defp check_form(%Ecto.Changeset{valid?: true}), do: :ok
  defp check_form(changeset), do: {:error, Map.put(changeset, :action, :insert)}

  defp target(profile, opts) do
    %{
      profile_id: profile.id,
      host_user_id: profile.user_id,
      username: profile.username,
      poll_id: owned_poll_id(Keyword.get(opts, :poll), profile.user_id),
      meeting_id: owned_meeting_id(Keyword.get(opts, :meeting), profile.user_id)
    }
  end

  defp owned_poll_id(token, user_id) when is_binary(token) and token != "" do
    case Polls.get_poll_for_voting(token) do
      {:ok, %{user_id: ^user_id, id: id}} -> id
      _other -> nil
    end
  end

  defp owned_poll_id(_token, _user_id), do: nil

  defp owned_meeting_id(uid, user_id) when is_binary(uid) and uid != "" do
    case Meetings.get_meeting_by_uid_for_organizer(uid, user_id) do
      {:ok, %{id: id}} -> id
      _other -> nil
    end
  end

  defp owned_meeting_id(_uid, _user_id), do: nil

  defp alert(report, profile) do
    since = DateTime.add(Clock.utc_now(), -@recent_days, :day)

    AdminAlerts.report(:abuse_report_received,
      summary: "Abuse report about /#{profile.username}",
      context: %{
        report_id: report.id,
        profile_id: profile.id,
        username: profile.username,
        reason: report.reason,
        poll_id: report.poll_id,
        meeting_id: report.meeting_id,
        recent_count: AbuseReportQueries.count_for_profile_since(profile.id, since),
        recent_days: @recent_days,
        details: report.details && String.slice(report.details, 0, @alert_details_length)
      }
    )
  end
end
