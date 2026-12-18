defmodule TymeslotWeb.Themes.Shared.Components.LegalLinks do
  @moduledoc """
  The organiser's legal notice and privacy policy links, at the foot of every
  public booking page, and the link that reports the page for abuse, kept
  apart from them as a small, faint link in the page's bottom corner: guests
  who need it can find it, and nobody else should notice it.

  The links come from `Tymeslot.Profiles.public_legal_links/1`: the
  organiser's own, else the instance defaults. The page assigns them as
  `:legal_links` wherever it assigns `:organizer_profile`, and every theme's
  wrapper renders `footer/1` once, after the theme extensions and outside
  their `show_extensions` guard, so the payment return pages keep it. It sits
  inside the theme's page grid, which keeps it inside the booker root that
  the embed's auto-resize measures.

  Neutral class names here; the styling is shared by every theme, in
  `assets/css/scheduling/shared/components/legal-links.css`.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  attr :links, :map,
    required: true,
    doc: "`%{legal_notice_url:, privacy_policy_url:, report_url:}`, any URL nil, or nil for none"

  attr :report, :boolean,
    default: true,
    doc: "whether this page shows the abuse report link, when `report_url` is set"

  @doc """
  Renders a footer with a link for each of the organiser's URLs that is set,
  the legal notice first, and the abuse report link beside it rather than in
  it; each opens in a new tab. Nothing at all when none is set.
  """
  @spec footer(map()) :: Phoenix.LiveView.Rendered.t()
  def footer(assigns) do
    assigns =
      assign(assigns,
        legal_notice_url: assigns.links && assigns.links[:legal_notice_url],
        privacy_policy_url: assigns.links && assigns.links[:privacy_policy_url],
        report_url: assigns.report && assigns.links && assigns.links[:report_url]
      )

    ~H"""
    <footer
      :if={@legal_notice_url || @privacy_policy_url}
      class="legal-links"
      data-testid="legal-links"
    >
      <a
        :if={@legal_notice_url}
        href={@legal_notice_url}
        target="_blank"
        rel="noopener noreferrer"
        class="legal-links__link"
      >
        {dgettext("booking", "Legal notice")}
      </a>
      <a
        :if={@privacy_policy_url}
        href={@privacy_policy_url}
        target="_blank"
        rel="noopener noreferrer"
        class="legal-links__link"
      >
        {dgettext("booking", "Privacy policy")}
      </a>
    </footer>
    <a
      :if={@report_url}
      href={@report_url}
      target="_blank"
      rel="noopener noreferrer nofollow"
      class="report-page-link"
      data-testid="report-page-link"
    >
      {dgettext("booking", "Report this page")}
    </a>
    """
  end
end
