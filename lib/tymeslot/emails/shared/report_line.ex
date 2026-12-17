defmodule Tymeslot.Emails.Shared.ReportLine do
  @moduledoc """
  The "Received this email unexpectedly?" line at the foot of every email a
  host's account causes to be sent to someone who is not the host: booking,
  meeting and poll emails to attendees, guests and invitees. It links to the
  form that reports the host's page for abuse
  (`Tymeslot.AbuseReports.report_url/2`), so a person who was sent phishing
  or spam under the instance's name can say so.

  A template finds the URL with `url/1` (a meeting payload, which carries it
  as `:abuse_report_url`) or `for_host/2`, passes it as `report_url` to its
  layout (the transactional layout's organiser details, or
  `TemplateHelper.compile_system_template/4`'s stage options), which puts the
  line in the footer, and pipes the email through `put_text/2` once its
  plain-text body is set. Emails to the host themselves carry neither. A nil
  URL, as while reports are off, renders nothing.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AbuseReports
  alias Tymeslot.Emails.Shared.{Sanitise, Styles}
  alias Tymeslot.Profiles

  @doc "The report URL a meeting payload (`AppointmentBuilder`, `SeriesBuilder`) carries."
  @spec url(map()) :: String.t() | nil
  def url(%{abuse_report_url: url}), do: url
  def url(_details), do: nil

  @doc """
  The report URL for the host with `user_id`, naming the `:poll` (token) or
  `:meeting` (uid) in `target`, for an email whose payload does not carry
  one. Reads the host's profile only while reports are on.
  """
  @spec for_host(integer() | nil, keyword()) :: String.t() | nil
  def for_host(user_id, target \\ [])
  def for_host(nil, _target), do: nil

  def for_host(user_id, target) do
    if AbuseReports.enabled?() do
      user_id |> Profiles.get_profile() |> AbuseReports.report_url(target)
    end
  end

  @doc "Appends the plain-text line to `email`'s text body; unchanged for a nil URL."
  @spec put_text(Swoosh.Email.t(), String.t() | nil) :: Swoosh.Email.t()
  def put_text(email, nil), do: email

  def put_text(%Swoosh.Email{text_body: body} = email, url) when is_binary(body),
    do: %{email | text_body: body <> text(url)}

  @doc "The footer line, as an `<mj-text>` for the footer's column; `\"\"` for nil."
  @spec mjml(String.t() | nil) :: String.t()
  def mjml(nil), do: ""

  def mjml(url) when is_binary(url) do
    case Sanitise.sanitize_url(url) do
      nil -> ""
      href -> footer_text(href)
    end
  end

  defp footer_text(href) do
    link =
      ~s(<a href="#{href}" class="email-ink-link" style="color: #{Styles.ink_muted()}; text-decoration: underline;">) <>
        dgettext("emails", "Report it") <> "</a>"

    """
    <mj-text
      color="#{Styles.ink_muted()}"
      font-size="12px"
      align="center"
      line-height="1.6"
      padding="6px 0 0 0"
      css-class="email-ink-muted report-line"
    >
      #{dgettext("emails", "Received this email unexpectedly? %{report_link}", report_link: link)}
    </mj-text>
    """
  end

  @doc "The plain-text line, with the blank line before it; `\"\"` for nil."
  @spec text(String.t() | nil) :: String.t()
  def text(nil), do: ""

  def text(url) when is_binary(url) do
    "\n\n" <>
      dgettext("emails", "Received this email unexpectedly? Report it: %{url}", url: url)
  end
end
