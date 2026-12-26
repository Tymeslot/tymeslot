defmodule Tymeslot.Notifications.ChannelSwitchOffTest do
  @moduledoc """
  When a webhook, Slack or Telegram connection that keeps failing is switched
  off, and that its owner is told, once, by an email that names it.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :automation
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Slack
  alias Tymeslot.Telegram
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookQueries
  alias Tymeslot.Workers.EmailWorker

  @start ~U[2026-11-13 09:30:00Z]
  @action "send_channel_switched_off"

  setup do
    with_scoped_config(:tymeslot,
      email_service_module: EmailService,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    freeze_clock(@start)
    %{user: insert(:user, locale: "en")}
  end

  for {channel, factory, title} <- [
        {:webhook, :webhook, "Your webhook has been switched off"},
        {:slack, :slack_integration, "Your Slack connection has been switched off"},
        {:telegram, :telegram_integration, "Your Telegram connection has been switched off"}
      ] do
    describe "a #{channel} connection that keeps failing" do
      setup %{user: user} do
        %{
          channel: unquote(channel),
          integration: insert(unquote(factory), user: user, name: "Ops")
        }
      end

      test "goes on being sent to through an outage of less than a day", context do
        fail(context, 15)
        freeze_clock(DateTime.add(@start, 24 * 60 * 60 - 1, :second))
        fail(context, 1)

        assert %{is_active: true, disabled_at: nil, failure_count: 16} = reload(context)
        assert still_sent_to?(context)
        assert emails() == []
      end

      test "goes on being sent to for days while fewer than ten have failed", context do
        fail(context, 1)
        freeze_clock(DateTime.add(@start, 5, :day))
        fail(context, 8)

        assert %{is_active: true, failure_count: 9} = reload(context)
        assert emails() == []
      end

      test "is switched off at ten failures over a day, and its owner told once", context do
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 1, :day))
        fail(context, 1)

        assert %{is_active: false, disabled_at: %DateTime{}} = reload(context)
        refute still_sent_to?(context)

        # Deliveries that were under way fail as well.
        fail(context, 2)

        assert [job] = emails()
        assert :ok = EmailWorker.perform(job)

        assert_received {:email, email}
        assert [{_name, address}] = email.to
        assert address == context.user.email
        assert email.subject == unquote(title)

        for body <- [email.html_body, email.text_body] do
          assert body =~ "has failed for at least a day."
          assert body =~ "Ops"
          assert body =~ "/dashboard/automation"
        end
      end

      test "starts afresh with a delivery that arrives", context do
        fail(context, 9)
        {:ok, _integration} = succeed(context.channel, reload(context))

        freeze_clock(DateTime.add(@start, 2, :day))
        fail(context, 10)

        assert %{is_active: true, failure_count: 10} = reload(context)
        assert emails() == []
      end

      test "says nothing when its owner had switched it off", context do
        fail(context, 9)
        {:ok, _paused} = set_active(context, false)
        freeze_clock(DateTime.add(@start, 2, :day))
        fail(context, 1)

        assert %{is_active: false} = reload(context)
        assert emails() == []
      end

      test "starts afresh when its owner switches it on after a pause", context do
        fail(context, 12)
        {:ok, _paused} = set_active(context, false)
        freeze_clock(DateTime.add(@start, 2, :day))
        {:ok, _resumed} = set_active(context, true)
        fail(context, 1)

        assert %{is_active: true, failure_count: 1} = reload(context)
        assert emails() == []
      end

      test "stays on when the email cannot be queued", context do
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 1, :day))
        JobRefusal.refuse_inserts(JobRefusal.action(@action))

        assert {:error, :refused_by_test} = record_failure(context.channel, reload(context))
        assert %{is_active: true, disabled_at: nil} = reload(context)
      end

      test "sends nothing once it is switched on again, or deleted", context do
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 1, :day))
        fail(context, 1)
        [job] = emails()

        {:ok, on_again} = set_active(context, true)
        assert {:discard, "Channel switched on again since"} = EmailWorker.perform(job)

        Repo.delete!(on_again)
        assert {:discard, "User or channel not found"} = EmailWorker.perform(job)

        refute_received {:email, _email}
      end

      test "sends one email when it is switched off again before the first went out", context do
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 1, :day))
        fail(context, 1)
        [first] = emails()

        {:ok, _on_again} = set_active(context, true)
        # `disabled_at` is the wall clock, to the second: the first switch-off
        # is dated back so the two differ.
        first = put_in(first.args["disabled_at"], "2026-11-14T09:30:00Z")
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 3, :day))
        fail(context, 1)
        [second] = Enum.reject(emails(), &(&1.id == first.id))

        assert {:discard, "Channel switched on again since"} = EmailWorker.perform(first)
        refute_received {:email, _email}

        assert :ok = EmailWorker.perform(second)
        assert_received {:email, _email}
      end
    end
  end

  # What no retry can mend switches the connection off at the first failure.
  for {channel, factory, stored, sentence} <- [
        {Slack, :slack_integration, "token_revoked", "Slack no longer accepts Tymeslot's access"},
        {Slack, :slack_integration, "channel_not_found", "Slack can no longer find the channel"},
        {Telegram, :telegram_integration, "invalid_token",
         "Telegram no longer accepts the bot token"},
        {Telegram, :telegram_integration, "bot_kicked", "it was removed from the chat"}
      ] do
    test "#{inspect(channel)} tells its owner at once of #{stored}, and once", %{user: user} do
      integration = insert(unquote(factory), user: user)

      assert {:ok, %{is_active: false}} =
               unquote(channel).auto_disable(integration, unquote(stored))

      assert {:ok, %{is_active: false}} =
               unquote(channel).auto_disable(integration, unquote(stored))

      assert [job] = emails()
      assert :ok = EmailWorker.perform(job)

      assert_received {:email, email}
      assert email.text_body =~ unquote(sentence)
    end
  end

  test "a connection still waiting for its channel stops nothing, so nobody is told", %{
    user: user
  } do
    slack = insert(:slack_integration, user: user, channel_id: nil)
    telegram = insert(:telegram_integration, user: user, chat_id: nil)

    assert {:ok, _disabled} = Slack.auto_disable(slack, "token_revoked")
    assert {:ok, _disabled} = Telegram.auto_disable(telegram, "invalid_token")

    assert emails() == []
  end

  defp fail(context, times) do
    for _failure <- 1..times do
      assert {:ok, _integration} = record_failure(context.channel, reload(context))
    end
  end

  defp record_failure(:webhook, webhook),
    do: Webhooks.record_delivery_failure(webhook, "HTTP 503")

  defp record_failure(:slack, integration), do: Slack.record_failure(integration, "http_503")

  defp record_failure(:telegram, integration),
    do: Telegram.record_failure(integration, "HTTP 503")

  defp succeed(:webhook, webhook), do: WebhookQueries.record_success(webhook)
  defp succeed(:slack, integration), do: Slack.record_success(integration)
  defp succeed(:telegram, integration), do: Telegram.record_success(integration)

  defp set_active(%{channel: :webhook, user: user, integration: %{id: id}}, active?),
    do: Webhooks.set_webhook_active(user.id, id, active?)

  defp set_active(%{channel: :slack} = context, true),
    do: Slack.reenable_integration(reload(context))

  defp set_active(%{channel: :telegram} = context, true),
    do: Telegram.reenable_integration(reload(context))

  defp set_active(%{channel: :slack} = context, false),
    do: Slack.set_integration_active(reload(context), false)

  defp set_active(%{channel: :telegram} = context, false),
    do: Telegram.set_integration_active(reload(context), false)

  defp still_sent_to?(%{channel: channel, user: user, integration: %{id: id}}) do
    meeting = insert(:meeting, organizer_user_id: user.id)
    context = %{webhook: Webhooks, slack: Slack, telegram: Telegram}[channel]

    {id, :ok} in context.schedule_for_event(user.id, "meeting.created", meeting)
  end

  defp reload(%{integration: integration}), do: Repo.reload!(integration)

  defp emails, do: all_enqueued(worker: EmailWorker, args: %{"action" => @action})
end
