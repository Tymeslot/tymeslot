defmodule Tymeslot.Notifications.ChannelSwitchOffTest do
  @moduledoc """
  When a webhook, Slack or Telegram connection that keeps failing is switched
  off.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :automation
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Slack
  alias Tymeslot.Telegram
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookQueries

  @start ~U[2026-11-13 09:30:00Z]

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    freeze_clock(@start)
    %{user: insert(:user)}
  end

  for {channel, factory} <- [
        {:webhook, :webhook},
        {:slack, :slack_integration},
        {:telegram, :telegram_integration}
      ] do
    describe "a #{channel} connection that keeps failing" do
      setup %{user: user} do
        %{
          channel: unquote(channel),
          integration: insert(unquote(factory), user: user)
        }
      end

      test "goes on being sent to through an outage of less than a day", context do
        fail(context, 15)
        freeze_clock(DateTime.add(@start, 24 * 60 * 60 - 1, :second))
        fail(context, 1)

        assert %{is_active: true, disabled_at: nil, failure_count: 16} = reload(context)
        assert still_sent_to?(context)
      end

      test "goes on being sent to for days while fewer than ten have failed", context do
        fail(context, 1)
        freeze_clock(DateTime.add(@start, 5, :day))
        fail(context, 8)

        assert %{is_active: true, failure_count: 9} = reload(context)
      end

      test "is switched off at ten failures over a day", context do
        fail(context, 9)
        freeze_clock(DateTime.add(@start, 1, :day))
        fail(context, 1)

        assert %{is_active: false, disabled_at: %DateTime{}} = reload(context)
        refute still_sent_to?(context)
      end

      test "starts afresh with a delivery that arrives", context do
        fail(context, 9)
        {:ok, _integration} = succeed(context.channel, reload(context))

        freeze_clock(DateTime.add(@start, 2, :day))
        fail(context, 10)

        assert %{is_active: true, failure_count: 10} = reload(context)
      end
    end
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

  defp still_sent_to?(%{channel: channel, user: user, integration: %{id: id}}) do
    meeting = insert(:meeting, organizer_user_id: user.id)
    context = %{webhook: Webhooks, slack: Slack, telegram: Telegram}[channel]

    {id, :ok} in context.schedule_for_event(user.id, "meeting.created", meeting)
  end

  defp reload(%{integration: integration}), do: Repo.reload!(integration)
end
