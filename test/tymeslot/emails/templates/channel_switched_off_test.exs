defmodule Tymeslot.Emails.Templates.ChannelSwitchedOffTest do
  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :automation

  alias Tymeslot.Emails.Templates.ChannelSwitchedOff

  @user %{id: 1, email: "user@example.com", name: "Test User"}

  describe "render/4" do
    test "names the connection, says what stopped and links to Automation" do
      email = ChannelSwitchedOff.render(@user, :webhook, "CRM", :failure_limit)

      assert email.to == [{"Test User", "user@example.com"}]
      assert email.subject == "Your webhook has been switched off"
      assert email.html_body =~ "no longer sends your booking events to"

      for body <- [email.html_body, email.text_body] do
        assert body =~ "Open Automation"
        assert body =~ "/dashboard/automation"
      end
    end

    for {channel, reason, sentence} <- [
          {:webhook, :failure_limit, ~s(Every message to "Ops" has failed for at least a day.)},
          {:webhook, :unknown, ~s("Ops" no longer accepts messages from Tymeslot.)},
          {:slack, :failure_limit, ~s(Every message to "Ops" has failed for at least a day.)},
          {:slack, :token_revoked, ~s(Slack no longer accepts Tymeslot's access for "Ops".)},
          {:slack, :account_inactive,
           ~s(The Slack account or workspace behind "Ops" is no longer active.)},
          {:slack, :channel_not_found, ~s(Slack can no longer find the channel "Ops" posts to.)},
          {:slack, :webhook_url_revoked,
           ~s(The webhook URL that "Ops" posts to has been removed in Slack.)},
          {:telegram, :failure_limit, ~s(Every message to "Ops" has failed for at least a day.)},
          {:telegram, :token_revoked, ~s(Telegram no longer accepts the bot token of "Ops".)},
          {:telegram, :bot_blocked,
           ~s(The bot that posts for "Ops" has been blocked in Telegram.)},
          {:telegram, :channel_not_found,
           ~s(The bot can no longer reach the Telegram chat of "Ops")}
        ] do
      test "says why a #{channel} connection was switched off for #{reason}" do
        email = ChannelSwitchedOff.render(@user, unquote(channel), "Ops", unquote(reason))

        assert email.text_body =~ unquote(sentence)
      end
    end

    test "escapes the owner's name for the connection in the markup" do
      email = ChannelSwitchedOff.render(@user, :slack, "<b>Ops</b>", :failure_limit)

      assert email.text_body =~ "<b>Ops</b>"
      refute email.html_body =~ "<b>Ops</b>"
      assert email.html_body =~ "&lt;b&gt;Ops&lt;/b&gt;"
    end

    test "is written in the recipient's language" do
      user = Map.put(@user, :locale, "de")
      email = ChannelSwitchedOff.render(user, :slack, "Ops", :failure_limit)

      assert email.subject == "Ihre Slack-Verbindung wurde deaktiviert"
      assert email.text_body =~ "Automatisierung öffnen"
      refute email.text_body =~ "Open Automation"
    end
  end
end
