defmodule TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabelsTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :integrations
  @moduletag :components
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.Exchange.SyncErrors, as: ExchangeSyncErrors
  alias Tymeslot.Integrations.Shared.StoredReason
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels

  describe "calendar_notice/2" do
    @unhealthy %{status: :unhealthy}
    @healthy %{status: :healthy}

    test "shows the stored sync error while the connection is unhealthy" do
      integration = %{
        is_active: true,
        needs_reauth: false,
        sync_error: "The calendar server refused the request."
      }

      assert ConnectionLabels.calendar_notice(integration, @unhealthy) ==
               "The calendar server refused the request."
    end

    test "keeps it to itself after a single failure, while the connection is healthy" do
      integration = %{is_active: true, needs_reauth: false, sync_error: "Anything"}

      assert ConnectionLabels.calendar_notice(integration, @healthy) == nil
      assert ConnectionLabels.calendar_notice(integration, nil) == nil
    end

    # A sync that completed but for a mailbox the connection lists keeps the
    # connection healthy; the owner still has to hear about that mailbox.
    test "shows a mailbox's refusal while the connection is healthy" do
      notice =
        "Tymeslot could not read the busy times of a mailbox you added: ask its owner to share their calendar with you, or remove it."

      integration = %{is_active: true, needs_reauth: false, sync_error: notice}

      assert ConnectionLabels.calendar_notice(integration, @healthy) == notice
      assert ConnectionLabels.calendar_notice(integration, nil) == notice
    end

    test "shows a mailbox that could not be reached while the connection is healthy" do
      notice =
        "Tymeslot could not reach a mailbox you added. Its last known busy times are kept until the next sync reads it again."

      integration = %{is_active: true, needs_reauth: false, sync_error: notice}

      assert ConnectionLabels.calendar_notice(integration, @healthy) == notice
    end

    test "shows that Exchange will not list some days while the connection is healthy" do
      notice = ExchangeSyncErrors.message(:items_unlisted)
      integration = %{is_active: true, needs_reauth: false, sync_error: notice}

      assert ConnectionLabels.calendar_notice(integration, @healthy) =~
               "hold more events than the server will list"
    end

    test "names an event that could not be read while the connection is healthy" do
      sync_error =
        StoredReason.with_bindings(
          "Tymeslot could not read some events or dates in this calendar, such as “%{event}”, so visitors may be able to book those times. Check the events in your calendar app.",
          event: "Night shift"
        )

      integration = %{is_active: true, needs_reauth: false, sync_error: sync_error}

      assert ConnectionLabels.calendar_notice(integration, @healthy) =~ "such as “Night shift”"
    end

    test "names the mailbox a notice was stored for" do
      sync_error =
        ExchangeSyncErrors.message(
          {:delegated_mailbox_unreachable, "sam@example.com", :not_found}
        )

      integration = %{is_active: true, needs_reauth: false, sync_error: sync_error}

      assert ConnectionLabels.calendar_notice(integration, @healthy) ==
               "The mailbox sam@example.com does not exist on this server."
    end

    # English answers every lookup with the msgid itself, so only another
    # locale shows the address reaching the translation.
    test "names the mailbox in the viewer's locale" do
      sync_error =
        ExchangeSyncErrors.message(
          {:delegated_mailbox_unreachable, "sam@example.com", :not_found}
        )

      integration = %{is_active: true, needs_reauth: false, sync_error: sync_error}

      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        assert ConnectionLabels.calendar_notice(integration, @healthy) ==
                 "Das Postfach sam@example.com gibt es auf diesem Server nicht."
      end)
    end

    # Every other writer stores a bare msgid, which is still translated as it
    # is shown.
    test "translates a plain stored msgid into the viewer's locale" do
      integration = %{
        is_active: true,
        needs_reauth: false,
        sync_error: "The calendar server refused the request."
      }

      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        assert ConnectionLabels.calendar_notice(integration, @unhealthy) ==
                 "Der Kalenderserver hat die Anfrage abgelehnt."
      end)
    end

    test "gives the reconnection reason first, paused or not" do
      flagged = %{is_active: false, needs_reauth: true, sync_error: "Please reconnect."}

      assert ConnectionLabels.calendar_notice(flagged, @unhealthy) == "Please reconnect."
    end

    test "has nothing to say once a sync has cleared the error" do
      cleared = %{is_active: true, needs_reauth: false, sync_error: nil}

      assert ConnectionLabels.calendar_notice(cleared, @unhealthy) == nil
    end
  end

  describe "reconnect_reason/1" do
    # The video card's notice: unchanged by calendar cards showing failures.
    test "keeps an unflagged connection's sync error to itself" do
      assert ConnectionLabels.reconnect_reason(%{needs_reauth: false, sync_error: "Timed out"}) ==
               nil
    end
  end

  describe "server_label/1" do
    # The defect this guards: two self-hosted instances behind one host (the
    # ordinary shape of a staging server or a reverse proxy) used to render as
    # the same line, because only the hostname was shown.
    test "keeps the port and the path, so two instances on one host differ" do
      assert ConnectionLabels.server_label("http://localhost:8080/nextcloud") ==
               "localhost:8080/nextcloud"

      assert ConnectionLabels.server_label("http://localhost:8081/nc") == "localhost:8081/nc"
    end

    test "drops the scheme and a port the scheme implies" do
      assert ConnectionLabels.server_label("https://cloud.example.com") == "cloud.example.com"
      assert ConnectionLabels.server_label("http://cloud.example.com:80") == "cloud.example.com"
    end

    # Not every provider rejects a base URL carrying credentials (MiroTalk's
    # validation strips the userinfo for its SSRF guard rather than refusing the
    # URL), so a stored password must be dropped here rather than printed.
    test "never renders credentials embedded in the URL" do
      label = ConnectionLabels.server_label("https://admin:hunter2@meet.example.com:8443/room")

      assert label == "meet.example.com:8443/room"
      refute label =~ "hunter2"
      refute label =~ "admin"
    end

    test "returns nil for a missing or unparseable server" do
      assert ConnectionLabels.server_label(nil) == nil
      assert ConnectionLabels.server_label("") == nil
      assert ConnectionLabels.server_label("not a url") == nil
    end
  end
end
