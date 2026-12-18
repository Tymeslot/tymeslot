defmodule Tymeslot.AbuseReports.Alerting do
  @moduledoc """
  Tells the operator about abuse reports in bundles: at most one
  `:abuse_report_received` admin alert an hour for the whole instance, each
  carrying the reports not yet sent, about however many pages. One alert
  carries at most 200, the oldest; the rest go out in the next, an hour
  later, so a flood of reports cannot grow an alert without bound.

  A report stored more than an hour after the last alert is sent at once.
  One stored sooner waits for `Tymeslot.Workers.AbuseReportAlertWorker`,
  queued once for the end of that hour, which sends the reports still
  unsent, up to the same 200. The job checks the hour itself: one run late,
  after a newly stored report has already sent the next alert, queues the
  end of the new hour instead.
  `alerted_at` marks the reports an alert carried, so none is sent twice,
  and any left behind (a lost job, say) goes out with the next alert. Every
  decision is taken under one advisory lock, so two reports stored together
  cannot both open a new hour.

  Reports refused because their host's pages drew too many
  (`report_refused/1`) are not stored, so no alert carries them: they are
  counted in the daily digest instead.

  An alert that fails leaves its reports unmarked, and the worker retries
  it. The decision runs after the report has committed, in a transaction of
  its own, so a failure here never takes the report with it.
  """

  require Logger

  alias Tymeslot.AbuseReports.{AbuseReportQueries, AbuseReportSchema}
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.{EmailMasker, LogFormat}
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.AbuseReportAlertWorker

  # The shortest time between two alerts.
  @interval_minutes 60
  # How far back each page's count of reports looks.
  @recent_days 30
  # How many reports one alert carries; the rest wait for the next.
  @carried 200
  # How many of those it quotes, by id and text; the rest are counted.
  @quoted 25
  # How many pages it gives a line each; the rest are only named.
  @listed_pages 25
  # How much of each reporter's text it quotes.
  @details_length 300
  # How many pages the alert's summary names.
  @summary_pages 5
  # The context keys of the quoted reports, `report_01` onwards, so the rows
  # sort in the order the reports came in.
  @quote_keys Enum.map(
                1..@quoted,
                &:"report_#{String.pad_leading(Integer.to_string(&1), 2, "0")}"
              )

  @doc """
  Sends the waiting reports now if the last alert is at least an hour old,
  else makes sure the end of that hour is queued. Called once a report has
  been stored, never inside a transaction.

  An alert that fails is queued for the worker to retry at once. Whatever
  could not be sent or queued is logged and waits for the next alert; the
  report itself is already stored.
  """
  @spec report_stored() :: :ok
  def report_stored do
    case under_lock(&send_or_queue/1) do
      :ok -> :ok
      {:error, {:alert, _reason}} -> log_unqueued(queue(Clock.utc_now()))
      {:error, {:queue, _reason}} = unqueued -> log_unqueued(unqueued)
    end
  end

  @doc """
  Sends the reports not yet sent, as many as one alert carries, or makes sure
  the end of the hour is queued while the last alert is less than an hour old;
  nothing when no report waits. If the alert fails, the reports stay unsent
  and the error is returned, for the worker to retry. Never called inside a
  transaction.
  """
  @spec send_due() :: :ok | {:error, {:alert, term()} | {:queue, term()}}
  def send_due, do: under_lock(&send_or_queue/1)

  @doc """
  Tells the operator that a report about `profile` was refused because its
  pages drew too many: an info alert, which the daily digest lists once per
  host with how many were refused. Without it, the cap would hide a wave of
  genuine reports about an abusive page.
  """
  @spec report_refused(ProfileSchema.t()) :: :ok
  def report_refused(%ProfileSchema{user_id: user_id, username: username}) do
    _sent =
      AdminAlerts.report(:abuse_report_page_limited,
        summary: "Abuse reports about /#{username} refused: too many",
        context: %{user_id: user_id, username: username}
      )

    :ok
  end

  # Runs `fun` under the alerting lock, in a transaction rolled back when
  # `fun` fails, so a failed alert leaves its reports unmarked. Inside
  # another transaction the rollback would take the caller's work too.
  defp under_lock(fun) do
    with {:ok, :ok} <-
           Repo.transaction(fn ->
             :ok = AbuseReportQueries.lock_alerting()

             with {:error, reason} <- fun.(Clock.utc_now()), do: Repo.rollback(reason)
           end),
         do: :ok
  end

  defp send_or_queue(now) do
    case {AbuseReportQueries.count_unalerted(), next_alert_at(now)} do
      {0, _at} -> :ok
      {_waiting, :now} -> send_unsent(now)
      {_waiting, due} -> queue(due)
    end
  end

  defp next_alert_at(now) do
    with %DateTime{} = last <- AbuseReportQueries.last_alerted_at(),
         due = DateTime.add(last, @interval_minutes, :minute),
         true <- DateTime.after?(due, now) do
      due
    else
      _no_alert_this_hour -> :now
    end
  end

  defp queue(at) do
    case AbuseReportAlertWorker.schedule(at) do
      {:ok, _job} -> :ok
      {:error, reason} -> {:error, {:queue, reason}}
    end
  end

  defp log_unqueued(:ok), do: :ok

  defp log_unqueued({:error, {:queue, reason}}) do
    Logger.error("Abuse report alert could not be queued; the reports wait for the next alert",
      reason: LogFormat.reason(reason)
    )

    :ok
  end

  defp send_unsent(now) do
    case AbuseReportQueries.unalerted(@carried) do
      [] ->
        :ok

      reports ->
        :ok = AbuseReportQueries.mark_alerted(Enum.map(reports, & &1.id), now)

        left = AbuseReportQueries.count_unalerted()
        :ok = queue_rest(left, now)

        case alert(reports, left, now) do
          :ok -> :ok
          {:error, reason} -> {:error, {:alert, reason}}
        end
    end
  end

  # The reports an alert had no room for go out an hour after it, whether or
  # not another report comes in.
  defp queue_rest(0, _now), do: :ok

  defp queue_rest(_left, now),
    do: now |> DateTime.add(@interval_minutes, :minute) |> queue() |> log_unqueued()

  defp alert([first | _rest] = reports, left, now) do
    pages = pages(reports)
    {quoted, unquoted} = Enum.split(reports, @quoted)

    AdminAlerts.report(:abuse_report_received,
      summary: summary(reports, pages),
      context:
        Map.merge(
          %{
            report_count: length(reports),
            page_count: length(pages),
            first_report_id: first.id,
            report_ids: Enum.map(quoted, & &1.id),
            reasons: reasons(reports),
            pages: page_lines(pages, now),
            unquoted_count: length(unquoted),
            waiting_count: left,
            recent_days: @recent_days
          },
          quotes(quoted)
        )
    )
  end

  # One entry per host, the most reported first, under the username of
  # their latest report.
  defp pages(reports) do
    reports
    |> Enum.group_by(& &1.host_user_id)
    |> Enum.map(fn {host_user_id, [first | _rest] = host_reports} ->
      latest = List.last(host_reports)

      %{
        host_user_id: host_user_id,
        username: latest.username,
        profile_id: latest.profile_id,
        count: length(host_reports),
        first_report_id: first.id
      }
    end)
    |> Enum.sort_by(&{-&1.count, &1.first_report_id})
  end

  defp summary(reports, pages) do
    named = pages |> Enum.take(@summary_pages) |> Enum.map_join(", ", &"/#{&1.username}")
    others = length(pages) - @summary_pages
    more = if others > 0, do: " and #{others} more", else: ""

    "#{length(reports)} abuse report(s) about #{named}#{more}"
  end

  defp reasons(reports) do
    reports
    |> Enum.frequencies_by(& &1.reason)
    |> Enum.sort_by(fn {reason, count} -> {-count, reason} end)
    |> Enum.map_join(", ", fn {reason, count} -> "#{count} #{reason}" end)
  end

  # Every page is at least named: its reports are marked as sent, so no later
  # alert would mention them.
  defp page_lines(pages, now) do
    {listed, unlisted} = Enum.split(pages, @listed_pages)
    since = DateTime.add(now, -@recent_days, :day)
    recent = AbuseReportQueries.count_by_host_since(Enum.map(listed, & &1.host_user_id), since)
    lines = Enum.map_join(listed, "; ", &page_line(&1, recent))

    if unlisted == [] do
      lines
    else
      "#{lines}; and #{length(unlisted)} more: #{Enum.map_join(unlisted, ", ", &"/#{&1.username}")}"
    end
  end

  defp page_line(page, recent) do
    profile = if page.profile_id, do: "profile #{page.profile_id}", else: "account deleted"

    "/#{page.username} (user #{page.host_user_id}, #{profile}): #{page.count} new, " <>
      "#{Map.get(recent, page.host_user_id, 0)} in the last #{@recent_days} days"
  end

  # One context row per quoted report. The reporter's words come last in
  # the row: they are free text from the public internet.
  defp quotes(reports),
    do:
      @quote_keys
      |> Enum.zip(reports)
      |> Map.new(fn {key, report} -> {key, quote_line(report)} end)

  defp quote_line(%AbuseReportSchema{} = report) do
    about =
      [poll: report.poll_id, meeting: report.meeting_id]
      |> Enum.reject(fn {_kind, id} -> is_nil(id) end)
      |> Enum.map_join(fn {kind, id} -> ", #{kind} #{id}" end)

    "##{report.id} /#{report.username}, #{report.reason}#{about}#{details(report.details)}"
  end

  # Every admin alert masks the email addresses it carries, since it is logged
  # and queued as well as emailed. An address can be the evidence a report is
  # about, so a row that lost one says where the full text is. Masked before
  # the cut, which could otherwise leave part of an address no mask recognises.
  defp details(text) when is_binary(text) and text != "" do
    masked = text |> EmailMasker.mask_emails() |> quoted()
    note = if masked == quoted(text), do: "", else: " (address masked, see abuse_reports.details)"

    "#{note}: #{masked}"
  end

  defp details(_none), do: ""

  defp quoted(text), do: String.slice(text, 0, @details_length)
end
