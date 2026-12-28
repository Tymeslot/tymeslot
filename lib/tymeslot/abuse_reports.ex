defmodule Tymeslot.AbuseReports do
  @moduledoc """
  Reports from visitors that a host's public page, or a mail it caused, is
  being used for abuse.

  A booking page or poll shows owner-written content to anyone with the link,
  and its emails go out under the instance's sender, so the people who see
  phishing or spam are the ones who can tell the operator about it. Each
  report is stored and sent to the operator in an admin alert, bundled with
  the others of its hour (`Tymeslot.AbuseReports.Alerting`); a report never
  changes the page by itself, and nothing about it ever reaches
  the page's owner, who may be the one doing the harm.

  Off unless `config :tymeslot, :abuse_reports_enabled` is true (the
  `ABUSE_REPORTS_ENABLED` variable): on an instance whose only host is its
  operator, a report would only reach the person reported. It also stays off
  while admin alerts cannot reach anyone (`:admin_alerts_enabled` and a
  valid `:admin_alert_email`), since the reporter is told the report will be
  looked into. While it is off no page or email offers the link and the form
  is not served.

  Which hosts' pages offer the link is the instance's
  `Tymeslot.AbuseReports.PageLinkPolicy` (`page_report_url/1`).

  A report outlives the account it is about (`AbuseReportSchema`).
  """

  alias Tymeslot.AbuseReports.{AbuseReportQueries, AbuseReportSchema, Alerting, EveryPage}
  alias Tymeslot.AppEnv
  alias Tymeslot.Captcha
  alias Tymeslot.Clock
  alias Tymeslot.Demo
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Meetings
  alias Tymeslot.Polls
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Security.{Honeypot, RateLimiter}
  alias Tymeslot.Utils.UrlBuilder

  @type target_opts :: [poll: String.t() | nil, meeting: String.t() | nil]

  @type submit_error ::
          {:error, :disabled}
          | {:error, :rate_limited, String.t()}
          | {:error, Ecto.Changeset.t()}
          | {:error, Captcha.error()}
          | {:error, :not_found}
          | {:error, :page_limited}

  @doc "Whether this instance takes abuse reports: switched on, with an admin alert recipient."
  @spec enabled?() :: boolean()
  def enabled? do
    AppEnv.get_env(:tymeslot, :abuse_reports_enabled, false) == true and
      AdminAlerts.enabled?() and AdminAlerts.valid_email?(AdminAlerts.recipient())
  end

  @doc "The profile whose page at `username` can be reported, nil while reports are off."
  @spec reportable_profile(String.t()) :: ProfileSchema.t() | nil
  def reportable_profile(username) when is_binary(username),
    do: if(enabled?(), do: Profiles.get_profile_by_username(username))

  @doc "The reasons a report can give, in the order the form offers them."
  @spec reasons() :: [AbuseReportSchema.reason()]
  defdelegate reasons, to: AbuseReportSchema

  @doc "The longest details a report may carry, in characters."
  @spec details_max_length() :: pos_integer()
  defdelegate details_max_length, to: AbuseReportSchema

  @doc """
  The address of the form that reports `profile`'s pages, or nil while
  reports are off or the profile has no public address. A demo persona's
  page (`Tymeslot.Demo.demo_username?/1`) has no account behind it to
  report, so it gets nil too. `opts` names the
  poll (`poll:`, its public token) or meeting (`meeting:`, its id) the
  report is about, which the form passes back on submit. The link goes to
  guests and the recipients of forwarded mail, so it never names a meeting by
  its uid, with which anyone could cancel or move the booking.
  """
  @spec report_url(ProfileSchema.t() | %{username: String.t() | nil} | nil, target_opts()) ::
          String.t() | nil
  def report_url(profile, opts \\ [])

  def report_url(%{username: username}, opts) when is_binary(username) and username != "" do
    if enabled?() and not Demo.demo_username?(username) do
      UrlBuilder.abuse_report_url(
        username,
        Enum.reject(opts, fn {_key, value} -> value in [nil, ""] end)
      )
    end
  end

  def report_url(_profile, _opts), do: nil

  @doc """
  The report link `profile`'s public pages show: `report_url/2`'s, while the
  instance's `Tymeslot.AbuseReports.PageLinkPolicy` (`:abuse_report_link_policy`)
  offers it for the profile's user, else nil.
  """
  @spec page_report_url(ProfileSchema.t() | nil) :: String.t() | nil
  def page_report_url(%{user_id: user_id} = profile) when is_integer(user_id) do
    with url when is_binary(url) <- report_url(profile),
         true <- page_link_policy().show_page_link?(user_id) do
      url
    else
      _hidden -> nil
    end
  end

  def page_report_url(_profile), do: nil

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
  up neither the rate limit nor the bot check. The limit on reports about one
  host, whatever their source, comes last and answers `:page_limited`; the
  operator is told of it, since the report is not stored. A tripped honeypot
  returns `:honeypot`, which the form answers with the same thanks a person
  sees.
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
         {:ok, profile} <- fetch_profile(username),
         :ok <- check_page_limit(profile),
         do: record(form, target(profile, opts))
  end

  @doc """
  Sends the reports not yet sent to the operator, in one alert, for
  `Tymeslot.Workers.AbuseReportAlertWorker`. While the last alert is less
  than an hour old it queues the job for the end of that hour instead. A
  failed alert leaves the reports unsent and returns the error, so the job
  is retried.
  """
  @spec send_due_alert() :: :ok | {:error, {:alert, term()} | {:queue, term()}}
  defdelegate send_due_alert, to: Alerting, as: :send_due

  @doc """
  Deletes the reports made more than `days` days ago, for
  `Tymeslot.Workers.DataRetentionWorker`.
  """
  @spec prune_older_than(pos_integer()) :: {non_neg_integer(), nil}
  def prune_older_than(days) when is_integer(days) and days > 0,
    do: AbuseReportQueries.delete_before(DateTime.add(Clock.utc_now(), -days, :day))

  defp page_link_policy,
    do: AppEnv.get_env(:tymeslot, :abuse_report_link_policy, EveryPage)

  defp check_enabled, do: if(enabled?(), do: :ok, else: {:error, :disabled})

  defp fetch_profile(username) do
    case Profiles.get_profile_by_username(username) do
      %ProfileSchema{} = profile -> {:ok, profile}
      nil -> {:error, :not_found}
    end
  end

  defp check_page_limit(profile) do
    case RateLimiter.consume(:abuse_report_page, profile.user_id, 1) do
      :ok ->
        :ok

      {:error, {:rate_limited, _remaining}} ->
        :ok = Alerting.report_refused(profile)
        {:error, :page_limited}
    end
  end

  defp check_honeypot(params), do: if(Honeypot.tripped?(params), do: :honeypot, else: :ok)

  defp check_form(%Ecto.Changeset{valid?: true}), do: :ok
  defp check_form(changeset), do: {:error, Map.put(changeset, :action, :insert)}

  # The report commits before the alert is decided, so a failure to send or
  # queue the alert can neither lose the report nor fail the visitor's form.
  defp record(form, target) do
    with {:ok, report} <-
           AbuseReportQueries.insert(AbuseReportSchema.create_changeset(form, target)) do
      :ok = Alerting.report_stored()
      {:ok, report}
    end
  end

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

  # By id, as `report_url/2` names it, or by uid, as the links in emails
  # already delivered do.
  defp owned_meeting_id(ref, user_id) when is_binary(ref) and ref != "" do
    with {:error, :not_found} <- Meetings.get_meeting_for_organizer(ref, user_id),
         {:error, :not_found} <- Meetings.get_meeting_by_uid_for_organizer(ref, user_id) do
      nil
    else
      {:ok, %{id: id}} -> id
    end
  end

  defp owned_meeting_id(_ref, _user_id), do: nil
end
