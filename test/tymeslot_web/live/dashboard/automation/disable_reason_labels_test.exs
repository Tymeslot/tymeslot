defmodule TymeslotWeb.Dashboard.Automation.DisableReasonLabelsTest do
  @moduledoc """
  An auto-disabled Slack integration or webhook explains why on its card, in
  the reader's language. The stored reasons are a Slack error code or English
  text with the last error appended, and must never reach the page as stored.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :automation
  @moduletag :slack
  @moduletag :webhooks
  @moduletag :components

  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias TymeslotWeb.Dashboard.Automation.SlackCard
  alias TymeslotWeb.Dashboard.Automation.WebhookCard

  @card_assigns %{
    time_format: "24h",
    target: "#automation",
    on_edit: "edit",
    on_delete: "delete",
    on_toggle: "toggle",
    on_test: "test",
    on_view_deliveries: "deliveries"
  }

  # Each stored reason, with the label it shows in English and in German.
  @slack_reasons [
    {"token_revoked", "access was revoked in Slack", "Zugriff wurde in Slack widerrufen"},
    {"account_inactive", "the Slack workspace or account was deactivated",
     "Slack-Arbeitsbereich oder -Konto wurde deaktiviert"},
    {"channel_not_found", "the channel was deleted or the bot can no longer see it",
     "Kanal wurde gelöscht oder ist für den Bot nicht mehr sichtbar"},
    {"Too many consecutive failures: HTTP 503", "too many consecutive delivery failures",
     "zu viele aufeinanderfolgende Zustellfehler"}
  ]

  defp render_slack_card(reason, locale) do
    integration =
      build(:slack_integration,
        id: 1,
        disabled_at: ~U[2026-01-01 00:00:00Z],
        disabled_reason: reason
      )

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      render_component(&SlackCard.slack_card/1, Map.put(@card_assigns, :integration, integration))
    end)
  end

  defp render_webhook_card(reason, locale) do
    webhook = %{
      id: 1,
      name: "Bookings hook",
      url: "https://example.com/webhook",
      is_active: false,
      events: [],
      last_triggered_at: nil,
      last_status: nil,
      disabled_reason: reason
    }

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      render_component(&WebhookCard.webhook_card/1, Map.put(@card_assigns, :webhook, webhook))
    end)
  end

  describe "Slack card" do
    for {stored, english, german} <- @slack_reasons do
      test "labels #{inspect(stored)} instead of printing it" do
        html = render_slack_card(unquote(stored), "en")

        assert html =~ "Disabled: " <> unquote(english)
        refute html =~ unquote(stored)
      end

      test "labels #{inspect(stored)} in the reader's language" do
        html = render_slack_card(unquote(stored), "de")

        assert html =~ unquote(german)
        refute html =~ unquote(english)
      end
    end

    test "an unrecognised reason is shown as stored" do
      assert render_slack_card("something unexpected", "en") =~
               "Disabled: something unexpected"
    end
  end

  describe "webhook card" do
    test "labels the failure limit instead of printing the stored English text" do
      html = render_webhook_card("Too many consecutive failures: HTTP 503", "en")

      assert html =~ "Disabled: too many consecutive delivery failures"
      refute html =~ "Too many consecutive failures"
    end

    test "labels the failure limit in the reader's language" do
      html = render_webhook_card("Too many consecutive failures: HTTP 503", "de")

      assert html =~ "zu viele aufeinanderfolgende Zustellfehler"
      refute html =~ "Too many consecutive failures"
    end

    test "an unrecognised reason is shown as stored" do
      assert render_webhook_card("Disabled by an administrator", "en") =~
               "Disabled: Disabled by an administrator"
    end
  end
end
