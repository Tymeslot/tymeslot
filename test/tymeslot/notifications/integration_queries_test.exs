defmodule Tymeslot.Notifications.IntegrationQueriesTest do
  use Tymeslot.DataCase, async: true

  @moduletag :notifications
  @moduletag :queries

  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Notifications.IntegrationQueries
  alias Tymeslot.Slack.SlackIntegrationSchema
  alias Tymeslot.Telegram.TelegramIntegrationSchema

  # Each shared function is exercised against BOTH provider schemas to prove
  # the schema-parameterised boundary really works for every provider, not
  # just one. New providers should be added to this matrix as they land.

  for {provider, factory, schema} <- [
        {:slack, :slack_integration, SlackIntegrationSchema},
        {:telegram, :telegram_integration, TelegramIntegrationSchema}
      ] do
    describe "list_for_user/2 (#{provider})" do
      test "returns integrations for the user, newest first" do
        user = insert(:user)
        now = DateTime.utc_now(:second)
        _other_user = insert(unquote(factory))
        old = insert(unquote(factory), user: user, inserted_at: DateTime.add(now, -60, :second))
        new = insert(unquote(factory), user: user, inserted_at: now)

        result = IntegrationQueries.list_for_user(unquote(schema), user.id)

        assert Enum.map(result, & &1.id) == [new.id, old.id]
      end

      test "returns [] when the user has none" do
        user = insert(:user)
        assert IntegrationQueries.list_for_user(unquote(schema), user.id) == []
      end
    end

    describe "get/2 (#{provider})" do
      test "returns {:ok, row} when found" do
        integration = insert(unquote(factory))

        assert {:ok, found} = IntegrationQueries.get(unquote(schema), integration.id)
        assert found.id == integration.id
      end

      test "returns {:error, :not_found} when missing" do
        assert {:error, :not_found} =
                 IntegrationQueries.get(unquote(schema), -1)
      end
    end

    describe "get_for_user/3 (#{provider})" do
      test "returns {:ok, row} when ID and user match" do
        integration = insert(unquote(factory))

        assert {:ok, found} =
                 IntegrationQueries.get_for_user(
                   unquote(schema),
                   integration.id,
                   integration.user_id
                 )

        assert found.id == integration.id
      end

      test "returns {:error, :not_found} when user does not match" do
        integration = insert(unquote(factory))
        other_user = insert(:user)

        assert {:error, :not_found} =
                 IntegrationQueries.get_for_user(
                   unquote(schema),
                   integration.id,
                   other_user.id
                 )
      end
    end

    describe "delete/1 (#{provider})" do
      test "removes the row" do
        integration = insert(unquote(factory))

        assert {:ok, _deleted} = IntegrationQueries.delete(integration)

        assert {:error, :not_found} =
                 IntegrationQueries.get(unquote(schema), integration.id)
      end
    end

    describe "increment_failure/2 (#{provider})" do
      test "atomically increments failure_count" do
        integration = insert(unquote(factory), failure_count: 2)

        assert {:ok, updated} =
                 IntegrationQueries.increment_failure(unquote(schema), integration.id)

        assert updated.failure_count == 3
      end

      test "dates the run of failures by its first" do
        integration = insert(unquote(factory))

        freeze_clock(~U[2026-11-13 09:30:00Z])

        assert {:ok, first} =
                 IntegrationQueries.increment_failure(unquote(schema), integration.id)

        assert first.failing_since == ~U[2026-11-13 09:30:00Z]

        freeze_clock(~U[2026-11-14 09:30:00Z])
        assert {:ok, next} = IntegrationQueries.increment_failure(unquote(schema), integration.id)
        assert next.failing_since == ~U[2026-11-13 09:30:00Z]
      end

      test "returns {:error, :not_found} when row is gone" do
        assert {:error, :not_found} =
                 IntegrationQueries.increment_failure(unquote(schema), -1)
      end
    end

    describe "list_active_for_event/3 (#{provider})" do
      test "returns active integrations subscribed to the event" do
        user = insert(:user)

        active =
          insert(unquote(factory),
            user: user,
            events: ["meeting.created"],
            is_active: true
          )

        _inactive =
          insert(unquote(factory),
            user: user,
            events: ["meeting.created"],
            is_active: false
          )

        _disabled =
          insert(unquote(factory),
            user: user,
            events: ["meeting.created"],
            is_active: true,
            disabled_at: DateTime.utc_now(),
            disabled_reason: "test"
          )

        _wrong_event =
          insert(unquote(factory),
            user: user,
            events: ["meeting.cancelled"],
            is_active: true
          )

        result =
          IntegrationQueries.list_active_for_event(
            unquote(schema),
            user.id,
            "meeting.created"
          )

        assert Enum.map(result, & &1.id) == [active.id]
      end
    end

    describe "set_active/3 (#{provider})" do
      test "stores the state asked for" do
        integration = insert(unquote(factory), is_active: true)

        assert {:ok, off} =
                 IntegrationQueries.set_active(unquote(schema), integration, false)

        assert off.is_active == false

        assert {:ok, on} = IntegrationQueries.set_active(unquote(schema), off, true)
        assert on.is_active == true
      end
    end

    describe "record_success/2 (#{provider})" do
      test "stamps last_triggered_at and ends the run of failures" do
        integration = insert(unquote(factory), one_failure_from_switch_off())

        assert {:ok, updated} =
                 IntegrationQueries.record_success(unquote(schema), integration)

        assert updated.failure_count == 0
        assert updated.failing_since == nil
        assert %DateTime{} = updated.last_triggered_at
      end
    end

    describe "enable/2 (#{provider})" do
      test "re-enables an auto-disabled integration" do
        integration =
          insert(unquote(factory),
            is_active: false,
            disabled_at: DateTime.utc_now(),
            disabled_reason: "too many failures",
            failure_count: 11,
            failing_since: ~U[2026-11-13 09:30:00Z]
          )

        assert {:ok, enabled} = IntegrationQueries.enable(unquote(schema), integration)

        assert enabled.is_active == true
        assert is_nil(enabled.disabled_at)
        assert is_nil(enabled.disabled_reason)
        assert enabled.failure_count == 0
        assert enabled.failing_since == nil
      end
    end
  end

  # The delivery-log functions, against every channel's delivery table and
  # the foreign key naming its integration.
  for {provider, owner_factory, delivery_factory, owner_key, schema, foreign_key} <- [
        {:slack, :slack_integration, :slack_delivery, :integration,
         Tymeslot.Slack.SlackDeliverySchema, :integration_id},
        {:telegram, :telegram_integration, :telegram_delivery, :integration,
         Tymeslot.Telegram.TelegramDeliverySchema, :integration_id},
        {:webhooks, :webhook, :webhook_delivery, :webhook,
         Tymeslot.Webhooks.WebhookDeliverySchema, :webhook_id}
      ] do
    describe "delivery_stats/4 (#{provider})" do
      test "aggregates the integration's delivery rows over the period in one query" do
        owner = insert(unquote(owner_factory))
        other = insert(unquote(owner_factory))
        delivery = &insert(unquote(delivery_factory), [{unquote(owner_key), &1} | &2])

        delivery.(owner, response_status: 200, error_message: nil)
        delivery.(owner, response_status: 200, error_message: nil)
        delivery.(owner, response_status: 500, error_message: "boom")
        # A transport failure: no response at all, only an error.
        delivery.(owner, response_status: nil, error_message: "timeout")
        delivery.(other, response_status: 200, error_message: nil)

        delivery.(owner,
          response_status: 200,
          error_message: nil,
          inserted_at: DateTime.add(DateTime.utc_now(), -8, :day)
        )

        stats =
          IntegrationQueries.delivery_stats(
            unquote(schema),
            unquote(foreign_key),
            owner.id,
            7
          )

        assert stats == %{
                 total: 4,
                 successful: 2,
                 failed: 2,
                 success_rate: 50.0,
                 period_days: 7
               }
      end

      test "answers a zero success rate when there are no deliveries" do
        owner = insert(unquote(owner_factory))

        assert %{total: 0, success_rate: +0.0} =
                 IntegrationQueries.delivery_stats(
                   unquote(schema),
                   unquote(foreign_key),
                   owner.id,
                   7
                 )
      end
    end

    describe "list_deliveries/4 (#{provider})" do
      test "pages the integration's deliveries, newest first" do
        owner = insert(unquote(owner_factory))
        now = DateTime.utc_now()

        [newest, middle, oldest] =
          for minutes <- [1, 2, 3] do
            insert(unquote(delivery_factory), [
              {unquote(owner_key), owner},
              inserted_at: DateTime.add(now, -minutes, :minute)
            ])
          end

        insert(unquote(delivery_factory), [{unquote(owner_key), insert(unquote(owner_factory))}])

        page = fn opts ->
          unquote(schema)
          |> IntegrationQueries.list_deliveries(unquote(foreign_key), owner.id, opts)
          |> Enum.map(& &1.id)
        end

        assert page.([]) == [newest.id, middle.id, oldest.id]
        assert page.(limit: 1, offset: 1) == [middle.id]
      end
    end

    describe "cleanup_old_deliveries/2 (#{provider})" do
      test "deletes only rows older than the retention, and nothing for a bad value" do
        owner = insert(unquote(owner_factory))

        old =
          insert(unquote(delivery_factory), [
            {unquote(owner_key), owner},
            inserted_at: DateTime.add(DateTime.utc_now(), -31, :day)
          ])

        recent = insert(unquote(delivery_factory), [{unquote(owner_key), owner}])

        assert {0, nil} = IntegrationQueries.cleanup_old_deliveries(unquote(schema), 0)
        assert Repo.get(unquote(schema), old.id)

        assert {1, nil} = IntegrationQueries.cleanup_old_deliveries(unquote(schema), 30)
        refute Repo.get(unquote(schema), old.id)
        assert Repo.get(unquote(schema), recent.id)
      end
    end
  end

  # insert/1 and update/1 are exercised through the per-provider facades in
  # SlackQueriesTest / TelegramQueriesTest — they take changesets, so the
  # provider's changeset module is part of the input. The pure Repo.insert /
  # Repo.update wrappers here have nothing schema-specific to validate.

  describe "insert/1" do
    test "inserts a slack integration changeset" do
      user = insert(:user)

      changeset =
        SlackIntegrationSchema.create_changeset(%{
          user_id: user.id,
          name: "My Workspace",
          app_mode: :oauth,
          bot_token: "xoxb-token",
          team_id: "T1",
          channel_id: "C1",
          events: ["meeting.created"]
        })

      assert {:ok, integration} = IntegrationQueries.insert(changeset)
      assert integration.name == "My Workspace"
    end

    test "inserts a telegram integration changeset" do
      user = insert(:user)

      changeset =
        TelegramIntegrationSchema.create_changeset(%{
          user_id: user.id,
          name: "My Channel",
          bot_mode: :own,
          bot_token: "1234567890:ABCdefGHIjklMNOpqrSTUvwxyz123456789",
          chat_id: "999111",
          events: ["meeting.created"]
        })

      assert {:ok, integration} = IntegrationQueries.insert(changeset)
      assert integration.name == "My Channel"
    end

    test "returns {:error, changeset} when invalid" do
      invalid =
        SlackIntegrationSchema.create_changeset(%{name: nil})

      assert {:error, %Ecto.Changeset{}} = IntegrationQueries.insert(invalid)
    end
  end

  describe "update/1" do
    test "updates a slack integration" do
      integration = insert(:slack_integration)

      changeset = SlackIntegrationSchema.user_changeset(integration, %{name: "Renamed Slack"})

      assert {:ok, updated} = IntegrationQueries.update(changeset)
      assert updated.name == "Renamed Slack"
    end

    test "updates a telegram integration" do
      integration = insert(:telegram_integration)

      changeset =
        TelegramIntegrationSchema.user_changeset(integration, %{name: "Renamed Telegram"})

      assert {:ok, updated} = IntegrationQueries.update(changeset)
      assert updated.name == "Renamed Telegram"
    end
  end
end
