defmodule Tymeslot.Emails.Shared.MjmlEmail do
  @moduledoc """
  Base MJML template for Tymeslot transactional emails.

  ## Anatomy

  Every transactional email now opens with a **stage band** — a full-width
  intent-coloured section whose gradient and eyebrow label tell the reader what
  kind of email this is before they read a word. Underneath the stage band an
  **organiser strip** shows the avatar, name, and title on a neutral surface.
  Content flows below into a warm off-white card, and the email closes with a
  quiet hairline footer carrying the wordmark.

  The intent is declared by the caller — `:intent` and `:eyebrow` are required
  keys on `organizer_details`. There is no inference, no default, and no
  fallback: an email that doesn't know its own intent fails to render.
  """

  require Logger

  import Swoosh.Email

  alias Swoosh.Attachment
  alias Tymeslot.AppEnv
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Shared.{AvatarHelper, Frame, ReportLine, Sanitise, Stage, Styles, Urls}
  alias Tymeslot.Emails.Shared.Styles.{CSS, Tokens}
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Mailer
  alias Tymeslot.Mailer.Providers

  use Gettext, backend: TymeslotWeb.Gettext

  @type organizer_details :: %{
          required(:intent) => Tokens.intent(),
          required(:eyebrow) => String.t(),
          optional(:name) => String.t() | nil,
          optional(:avatar_url) => String.t() | nil,
          optional(:title) => String.t() | nil,
          optional(:stage_title) => String.t() | nil,
          optional(:stage_subtitle) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc "Compiles MJML to HTML, raising on error."
  @spec compile_mjml(String.t()) :: String.t()
  def compile_mjml(mjml_content) do
    # With no font map, MJML links Google Fonts for any of its default web
    # fonts (Roboto among them) the font stack names, so every open would
    # reach Google. An empty map links none, whatever the stack says.
    case Mjml.to_html(mjml_content, fonts: %{}) do
      {:ok, html} -> html
      {:error, errors} -> raise "MJML compilation failed: #{inspect(errors)}"
    end
  end

  @typedoc """
  Tracking category. Controls open tracking, and on Postmark the message
  stream the email is routed through. Links are never rewritten for click
  tracking, whatever the category.

    * `:transactional` — confirmations, security alerts, receipts. No opens,
      sent on the default `outbound` (transactional) stream. Safer for spam
      filters and respects user privacy.
    * `:lifecycle` — onboarding / billing nudges where engagement metrics are
      genuinely useful (welcome, trial ending, dunning). Opens on, still on
      `outbound`.
    * `:marketing` — bulk newsletters and announcements. Opens on, sent on the
      `broadcast` stream so reputation is isolated from transactional mail.

  The category itself is stashed on the email via `Tymeslot.Mailer.put_tracking/2`
  rather than resolved here: `Tymeslot.Mailer.deliver/2` reads it back at the
  delivery choke point and applies
  `Tymeslot.Mailer.Providers.tracking_options/2` for whichever provider is
  actually configured at send time. Only Postmark has message streams; on the
  other providers the stream half of the category has no equivalent and
  isolating bulk from transactional reputation is configured at the provider.
  """
  @type tracking :: Providers.tracking()

  @doc """
  Creates a base Swoosh email pre-configured for the given tracking category
  and with the Tymeslot logo attached inline (CID `tymeslot-logo.png`) so the
  system layout's logo header renders identically in every email client
  without needing an external URL.

  `sender:` selects the credential-free From snapshot carried by a booking's
  runtime details. Without it, the platform configuration supplies the identity.

  Defaults to `:transactional` — the safe choice for any email tied to a
  specific user action (booking confirmation, password reset, receipt).
  Override with `tracking: :lifecycle` or `tracking: :marketing` at the call
  site for templates that genuinely benefit from engagement metrics. The
  category is only stashed on the email here; `Tymeslot.Mailer.deliver/2`
  translates it into provider options at delivery time.
  """
  @spec base_email(keyword()) :: Swoosh.Email.t()
  def base_email(opts \\ []) do
    tracking = Keyword.get(opts, :tracking, :transactional)
    sender = Keyword.get(opts, :sender)

    new()
    |> from({fetch_from_name(sender), fetch_from_email(sender)})
    |> Mailer.put_tracking(tracking)
    |> attach_logo()
  end

  @doc """
  Creates an organizer's booking copy with replies directed to the attendee.

  Calendar attachments are intentionally absent: the organizer owns the calendar
  Tymeslot already updates. An iTIP attachment can make an iMIP-aware mail server
  import a duplicate event and send another invitation to the attendee.
  """
  @spec base_organizer_email(String.t(), map()) :: Swoosh.Email.t()
  def base_organizer_email(organizer_email, appointment_details) do
    base_email(sender: Map.get(appointment_details, :email_sender))
    |> to({appointment_details.organizer_name, organizer_email})
    |> put_reply_to(appointment_details.attendee_name, appointment_details.attendee_email)
  end

  @doc """
  Sets `Reply-To` to the other party of a booking, so that a reply reaches
  that person instead of the instance's sending mailbox, which is often a
  no-reply address. The existing `From` identity selects the comparison
  address, so custom SMTP and platform messages follow the same reply rules.

  Leaves the email untouched when there is no address (a group meeting's
  organiser copy has no single attendee), or when the address is the
  selected sender, where the header would add nothing.
  """
  @spec put_reply_to(Swoosh.Email.t(), String.t() | nil, String.t() | nil) :: Swoosh.Email.t()
  def put_reply_to(email, name, address) do
    if replies_reach_from?(address, email_from_address(email)),
      do: reply_to(email, {Sanitise.sanitize_for_header(name), String.trim(address)}),
      else: email
  end

  @doc """
  Uses the organizer's display name for platform mail while preserving an
  explicitly selected custom SMTP name and address.
  """
  @spec from_organizer(Swoosh.Email.t(), String.t() | nil, Sender.t() | nil) :: Swoosh.Email.t()
  def from_organizer(email, name, sender \\ nil)

  def from_organizer(email, _name, %Sender{kind: :custom_sender} = sender),
    do: from(email, {fetch_from_name(sender), fetch_from_email(sender)})

  def from_organizer(email, name, sender),
    do: from(email, {Sanitise.sanitize_for_header(name), fetch_from_email(sender)})

  @doc """
  Whether `put_reply_to/3` sets `Reply-To` for `address`, so that a reply
  reaches that person. A template that tells the reader to reply asks this
  first, since without the header a reply goes to the sending mailbox.
  """
  @spec replies_reach?(String.t() | nil, Sender.t() | nil) :: boolean()
  def replies_reach?(address, sender \\ nil),
    do: replies_reach_from?(address, fetch_from_email(sender))

  defp replies_reach_from?(address, from) when is_binary(address) do
    address = String.trim(address)
    address != "" and not same_address?(address, from)
  end

  defp replies_reach_from?(_address, _from), do: false

  defp email_from_address(%Swoosh.Email{from: {_name, address}}), do: address
  defp email_from_address(_email), do: fetch_from_email()

  defp same_address?(address, from),
    do: String.downcase(address) == String.downcase(String.trim(from))

  # Content-ID must match the attachment filename exactly: Swoosh's SendGrid
  # adapter derives the content_id from the filename (ignoring `cid:`), and
  # Mailgun drops `cid:` entirely and keys inline images by filename.
  # Postmark and AhaSend echo the `cid:` we set. Matching filename and cid
  # is the only value that renders correctly across all four.
  @logo_cid "tymeslot-logo.png"

  @doc "The Content-ID used for the inline logo attachment."
  @spec logo_cid() :: String.t()
  def logo_cid, do: @logo_cid

  @doc """
  Attaches the instance logo as an inline image — the custom logo when a
  self-hosted instance has uploaded one, the stock Tymeslot logo otherwise.
  Swallowed silently if neither PNG can be read: the email still sends, the
  logo simply won't render.

  The filename and cid stay fixed regardless of which logo is attached, for
  the ESP-compatibility reason documented on `@logo_cid`.
  """
  @spec attach_logo(Swoosh.Email.t()) :: Swoosh.Email.t()
  def attach_logo(email) do
    case Branding.logo_bytes() do
      {:ok, bytes} ->
        attachment(
          email,
          Attachment.new(
            {:data, bytes},
            filename: @logo_cid,
            content_type: "image/png",
            type: :inline,
            cid: @logo_cid
          )
        )

      :error ->
        Logger.warning(
          "No email logo could be read — emails will render without inline logo",
          path: Branding.stock_logo_path()
        )

        email
    end
  end

  @doc "Returns the selected sender address, or the platform default."
  @spec fetch_from_email(Sender.t() | nil) :: String.t()
  def fetch_from_email(sender \\ nil)
  def fetch_from_email(%Sender{from_address: address}), do: address
  def fetch_from_email(nil), do: get_config_email_setting(:from_email)

  @doc "Returns the selected sender display name, or the platform default."
  @spec fetch_from_name(Sender.t() | nil) :: String.t()
  def fetch_from_name(sender \\ nil)
  def fetch_from_name(%Sender{from_name: name}), do: name
  def fetch_from_name(nil), do: get_config_email_setting(:from_name)

  defp get_config_email_setting(key) do
    case AppEnv.get_env(:tymeslot, :email) do
      config when is_list(config) -> config[key]
      _other -> nil
    end
  end

  @doc """
  Renders the full MJML document for a transactional email.

  `organizer_details` carries the sender identity (organizer name, avatar,
  optional title), the required `:intent` and `:eyebrow` that drive the
  stage band, and for an email to anyone but the host the `:report_url` of
  the footer's abuse report line (`ReportLine`).
  """
  @spec base_mjml_template(String.t(), organizer_details()) :: String.t()
  def base_mjml_template(content, organizer_details) when is_map(organizer_details) do
    intent = Stage.fetch_required!(organizer_details, :intent)
    stage_eyebrow = Stage.fetch_required!(organizer_details, :eyebrow)

    raw_organizer_name = organizer_details[:name] || fetch_from_name()
    organizer_name = Sanitise.sanitize_for_email(raw_organizer_name)

    organizer_avatar =
      AvatarHelper.avatar_mjml(organizer_details[:avatar_url], raw_organizer_name)

    organizer_title =
      Sanitise.sanitize_for_email(organizer_details[:title] || Branding.brand_name())

    stage_title = organizer_details[:stage_title] || raw_organizer_name
    stage_subtitle = organizer_details[:stage_subtitle]

    Frame.wrap(%{
      title: dgettext("emails", "Message from %{name}", name: organizer_name),
      preview:
        dgettext("emails", "%{name} via %{brand}",
          name: organizer_name,
          brand: Sanitise.sanitize_for_email(Branding.brand_name())
        ),
      pre_card: logo_header(),
      stage: Stage.stage_band(intent, stage_eyebrow, stage_title, stage_subtitle),
      header: organizer_strip(organizer_avatar, organizer_name, organizer_title),
      body: content,
      footer: footer_strip(organizer_details[:report_url])
    })
  end

  @doc """
  The shared inline-logo header rendered above the stage band. Used by both
  the transactional and system layouts so every email references the
  attached logo via `cid:#{@logo_cid}` and never falls back to a plain
  attachment.
  """
  @spec logo_header() :: String.t()
  def logo_header do
    """
    <mj-section
      padding="4px 0 22px 0"
      background-color="#{Styles.canvas()}"
      css-class="email-canvas"
    >
      <mj-column>
        <mj-image
          src="cid:#{@logo_cid}"
          alt="#{Sanitise.sanitize_for_email(Branding.brand_name())}"
          href="#{Urls.get_app_url()}"
          width="150px"
          align="center"
          padding="0"
          border="0"
          css-class="#{CSS.logo_plate_class()}"
        />
      </mj-column>
    </mj-section>
    """
  end

  defp organizer_strip(avatar, name, title) do
    """
    <mj-section
      padding="18px 28px 14px 28px"
      background-color="#{Styles.surface()}"
      border-bottom="1px solid #{Styles.hairline()}"
      css-class="email-surface email-hairline-bottom"
    >
      <mj-group>
        <mj-column width="16%" vertical-align="middle">
          #{avatar}
        </mj-column>
        <mj-column width="84%" vertical-align="middle">
          <mj-text
            font-size="15px"
            font-weight="700"
            padding="0 0 2px 8px"
            align="left"
            line-height="1.2"
            color="#{Styles.ink()}"
            css-class="email-ink"
          >
            #{name}
          </mj-text>
          <mj-text
            font-size="12px"
            color="#{Styles.ink_muted()}"
            padding="0 0 0 8px"
            align="left"
            line-height="1.3"
            letter-spacing="0.02em"
            css-class="email-ink-muted"
          >
            #{title}
          </mj-text>
        </mj-column>
      </mj-group>
    </mj-section>
    """
  end

  defp footer_strip(report_url) do
    """
    <mj-section
      background-color="#{Styles.canvas_soft()}"
      border-radius="0 0 20px 20px"
      padding="18px 28px"
      css-class="email-canvas-soft"
    >
      <mj-column>
        <mj-text
          color="#{Styles.ink_muted()}"
          font-size="12px"
          align="center"
          line-height="1.6"
          letter-spacing="0.02em"
          css-class="email-ink-muted"
        >
          #{dgettext("emails", "Sent with care by")}
          <a href="#{Urls.get_app_url()}" class="wordmark email-ink-link" style="color: #{Styles.ink()}; text-decoration: none; font-weight: 800;">Tymeslot</a>
          · #{dgettext("emails", "scheduling that respects your time")}
        </mj-text>
        #{ReportLine.mjml(report_url)}
      </mj-column>
    </mj-section>
    """
  end
end
