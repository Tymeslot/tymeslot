defmodule TymeslotWeb.AbuseReportLiveTest do
  @moduledoc """
  The page a visitor reports a host's page from: it stores the report, says
  thank you, refuses what the domain refuses with a message, and does not
  exist while reports are off.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :security
  @moduletag :live

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.AbuseReportTestHelpers
  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.CaptchaTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.AbuseReports.AbuseReportSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.FailingAdminAlertNotifier
  alias Tymeslot.Workers.AbuseReportAlertWorker

  setup :capture_scoped_admin_alerts

  setup do
    enable_abuse_reports()
    use_provider(:none)
    %{profile: insert(:profile, username: "reported-#{System.unique_integer([:positive])}")}
  end

  # The reason is a `<.select>`, whose value posts through a hidden input that
  # `form/3` would refuse to fill, so the params go to `render_submit/2`.
  defp submit(view, params),
    do: view |> element("#abuse-report-form") |> render_submit(%{report: params})

  test "is not found while reports are off", %{conn: conn, profile: profile} do
    with_scoped_config(:tymeslot, :abuse_reports_enabled, false)

    assert_raise TymeslotWeb.NotFoundError, fn -> live(conn, ~p"/report/#{profile.username}") end
  end

  test "names the page and offers every reason", %{conn: conn, profile: profile} do
    {:ok, view, html} = live(conn, ~p"/report/#{profile.username}")

    assert html =~ "/#{profile.username}"
    assert has_element?(view, "#abuse-report-form [data-testid='submit-report']")

    for reason <- ~w(phishing spam impersonation harmful_content other) do
      assert has_element?(
               view,
               "#abuse-report-form [data-value='#{reason}'], #abuse-report-form option[value='#{reason}']"
             )
    end
  end

  test "stores the report, alerts the operator and thanks the reporter",
       %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    submit(view, %{reason: "phishing", details: "Fake bank login"})

    assert has_element?(view, "[data-testid='report-sent']", "Thank you for your report")
    refute has_element?(view, "#abuse-report-form")

    assert [%AbuseReportSchema{reason: :phishing, details: "Fake bank login"} = report] =
             Repo.all(AbuseReportSchema)

    assert report.profile_id == profile.id
    assert_receive {:send_alert, :abuse_report_received, %{report_ids: report_ids}}
    assert report_ids == [report.id]
  end

  test "addresses the reporter as the reported page does", %{conn: conn, profile: profile} do
    profile |> Changeset.change(guest_address_form: "informal") |> Repo.update!()
    path = ~p"/report/#{profile.username}?locale=de"

    conn
    |> get(path)
    |> html_response(200)
    |> assert_addressed("Teile den Betreibern dieser Website mit", "Teilen Sie")

    {:ok, view, _html} = live(conn, path)
    view |> render() |> assert_addressed("Was hast du gesehen?", "Was haben Sie gesehen?")

    view
    |> submit(%{reason: "phishing"})
    |> assert_addressed("Vielen Dank für deine Meldung", "Ihre Meldung")
  end

  test "keeps the report and thanks the reporter when the alert fails",
       %{conn: conn, profile: profile} do
    with_scoped_config(:tymeslot, :admin_alerts_impl, FailingAdminAlertNotifier)
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    submit(view, %{reason: "phishing"})

    assert has_element?(view, "[data-testid='report-sent']", "Thank you for your report")
    assert [%AbuseReportSchema{reason: :phishing, alerted_at: nil}] = Repo.all(AbuseReportSchema)
    assert [%Oban.Job{}] = all_enqueued(worker: AbuseReportAlertWorker)
  end

  test "keeps the poll the link was given for", %{conn: conn, profile: profile} do
    poll = insert(:poll, user: profile.user)
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}?poll=#{poll.token}")

    submit(view, %{reason: "spam"})

    assert [%AbuseReportSchema{poll_id: poll_id}] = Repo.all(AbuseReportSchema)
    assert poll_id == poll.id
  end

  test "asks for a reason before sending", %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    html = submit(view, %{reason: "", details: "No reason given"})

    assert html =~ "can&#39;t be blank"
    assert has_element?(view, "#abuse-report-form")
    assert Repo.all(AbuseReportSchema) == []
  end

  test "is not found for a username that is no profile's", %{conn: conn} do
    assert_raise TymeslotWeb.NotFoundError, fn -> live(conn, ~p"/report/nobody-here-at-all") end
  end

  test "says so when the page is gone by the time the report is sent",
       %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")
    Repo.delete!(profile)

    assert submit(view, %{reason: "spam"}) =~ "There is no page at this address to report."
    assert Repo.all(AbuseReportSchema) == []
  end

  test "refuses a flood from one connection", %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    for _report <- 1..3 do
      {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")
      submit(view, %{reason: "spam"})
    end

    assert submit(view, %{reason: "spam"}) =~ "Too many reports from your connection."
    assert length(Repo.all(AbuseReportSchema)) == 3
  end

  test "says the report was not sent when the host has drawn too many",
       %{conn: conn, profile: profile} do
    room = RateLimiter.remaining(:abuse_report_page, profile.user_id)
    :ok = RateLimiter.consume(:abuse_report_page, profile.user_id, room)
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    assert submit(view, %{reason: "spam"}) =~ "Your report could not be sent."
    refute has_element?(view, "[data-testid='report-sent']")
    assert Repo.all(AbuseReportSchema) == []
    assert_receive {:send_alert, :abuse_report_page_limited, %{user_id: user_id}}
    assert user_id == profile.user_id
  end

  test "thanks a bot that filled the honeypot without storing anything",
       %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, ~p"/report/#{profile.username}")

    submit(view, %{reason: "spam", feedback: "http://bot.example"})

    assert has_element?(view, "[data-testid='report-sent']")
    assert Repo.all(AbuseReportSchema) == []
    refute_receive {:send_alert, _type, _payload}
  end
end
