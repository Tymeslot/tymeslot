defmodule Tymeslot.Integrations.Calendar.ReconnectionTest do
  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Factory
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.TelemetryCapture

  describe "reconnect/3" do
    setup do
      integration = insert_decrypted_caldav_integration(%{needs_reauth: true})
      %{integration: integration}
    end

    test "same credentials: returns :needs_calendar_selection so caller can add more calendars",
         %{integration: integration} do
      # Bug fix: previously `:password_only` short-circuited straight to a
      # save, hiding the calendar picker. Users with partial selections then
      # had no way to add the unselected ones without deleting the
      # integration. Reconnect now always surfaces the full calendar list.
      params = %{
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "newpass"
      }

      discover = fn _provider, _url, _username, _password ->
        {:ok,
         %{
           calendars: [
             %{
               "id" => "/calendars/alice/default/",
               "path" => "/calendars/alice/default/",
               "name" => "Default",
               "type" => "calendar"
             },
             %{
               "id" => "/calendars/alice/work/",
               "path" => "/calendars/alice/work/",
               "name" => "Work",
               "type" => "calendar"
             }
           ],
           discovery_credentials: %{
             url: "https://caldav.example.com",
             username: "alice",
             password: "newpass"
           }
         }}
      end

      assert {:ok, :needs_calendar_selection, payload} =
               Reconnection.reconnect(integration, params, discover: discover)

      assert Enum.map(payload.calendars, & &1["path"]) == [
               "/calendars/alice/default/",
               "/calendars/alice/work/"
             ]

      assert payload.credentials.url == "https://caldav.example.com"
      assert payload.credentials.username == "alice"

      # The DB record is untouched until the caller calls
      # finalise_account_change/3 with the user's picks.
      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
    end

    test "url change: returns :needs_calendar_selection with discovered calendars", %{
      integration: integration
    } do
      params = %{
        "url" => "https://caldav.new.example.com",
        "username" => "alice",
        "password" => "newpass"
      }

      discover = fn _provider, _url, _username, _password ->
        {:ok,
         %{
           calendars: [
             %{
               "id" => "/new-path/",
               "path" => "/new-path/",
               "name" => "Home",
               "type" => "calendar"
             }
           ],
           discovery_credentials: %{
             url: "https://caldav.new.example.com",
             username: "alice",
             password: "newpass"
           }
         }}
      end

      assert {:ok, :needs_calendar_selection, payload} =
               Reconnection.reconnect(integration, params, discover: discover)

      assert [%{"path" => "/new-path/"}] = payload.calendars
      assert payload.credentials.url == "https://caldav.new.example.com"
    end

    test "discovery failure: propagates the discovery error", %{integration: integration} do
      params = %{
        "url" => "https://caldav.new.example.com",
        "username" => "alice",
        "password" => "newpass"
      }

      discover_fail = fn _provider, _url, _username, _password -> {:error, :timeout} end

      assert {:error, :timeout} =
               Reconnection.reconnect(integration, params, discover: discover_fail)
    end

    test "auth-style discovery error maps to :invalid_credentials", %{integration: integration} do
      # `Calendar.discover_and_filter_calendars/5` surfaces failures as
      # `{category, message}`, the category having been derived from the raw
      # provider error before the message was localised. Reconnection must
      # turn the `:auth` category into `:invalid_credentials` so the modal can
      # show a credentials-style error rather than a generic "something went
      # wrong" message.
      params = %{
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "wrongpass"
      }

      discover_auth_fail = fn _provider, _url, _username, _password ->
        {:error, {:auth, "Authentication failed for CalDAV server."}}
      end

      assert {:error, :invalid_credentials} =
               Reconnection.reconnect(integration, params, discover: discover_auth_fail)

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
    end

    test "auth mapping ignores the message wording", %{integration: integration} do
      # Regression: classification used to be re-derived by matching English
      # keywords against the message, so a translated message silently fell
      # through to the generic branch. The message below carries no English
      # keyword at all; only the category may be consulted.
      params = %{
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "wrongpass"
      }

      discover_auth_fail = fn _provider, _url, _username, _password ->
        {:error, {:auth, "Authentifizierung für CalDAV-Server fehlgeschlagen."}}
      end

      assert {:error, :invalid_credentials} =
               Reconnection.reconnect(integration, params, discover: discover_auth_fail)
    end

    test "a server that could not be reached keeps its category with the message", %{
      integration: integration
    } do
      params = %{
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "newpass"
      }

      for category <- [:network, :timeout] do
        discover_fail = fn _provider, _url, _username, _password ->
          {:error, {category, "Zeitüberschreitung der Verbindung."}}
        end

        assert Reconnection.reconnect(integration, params, discover: discover_fail) ==
                 {:error, {category, "Zeitüberschreitung der Verbindung."}}
      end
    end

    test "any other discovery error surfaces its message alone", %{integration: integration} do
      params = %{
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "newpass"
      }

      discover_fail = fn _provider, _url, _username, _password ->
        {:error, {:permission, "Zugriff verweigert."}}
      end

      assert {:error, "Zugriff verweigert."} =
               Reconnection.reconnect(integration, params, discover: discover_fail)
    end

    test "passes the integration's provider through to discover for non-caldav providers" do
      integration =
        insert_decrypted_caldav_integration(%{
          provider: "nextcloud",
          base_url: "https://cloud.example.com/remote.php/dav"
        })

      params = %{
        "url" => "https://new.cloud.example.com/remote.php/dav",
        "username" => "alice",
        "password" => "newpass"
      }

      test_pid = self()

      discover = fn provider, _url, _username, _password ->
        send(test_pid, {:discover_called_with, provider})

        {:ok,
         %{
           calendars: [
             %{"id" => "/c/", "path" => "/c/", "name" => "C", "type" => "calendar"}
           ],
           discovery_credentials: %{
             url: "https://new.cloud.example.com/remote.php/dav",
             username: "alice",
             password: "newpass"
           }
         }}
      end

      assert {:ok, :needs_calendar_selection, _payload} =
               Reconnection.reconnect(integration, params, discover: discover)

      assert_received {:discover_called_with, "nextcloud"}
    end
  end

  describe "finalise_account_change/3" do
    setup do
      integration = insert_decrypted_caldav_integration(%{})
      %{integration: integration}
    end

    test "a saved account change reports the integration as reconnected",
         %{integration: integration} do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reconnected]])

      payload = %{
        credentials: %{url: "https://caldav.example.com", username: "bob", password: "bobpass"},
        calendars: [%{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"}]
      }

      assert {:ok, _updated} = Reconnection.finalise_account_change(integration, payload, ["/a/"])

      assert_received {[:tymeslot, :integration, :reconnected], ^ref, %{count: 1},
                       %{kind: :calendar, provider: :caldav}}
    end

    test "an account change with no calendar picked is not a reconnect",
         %{integration: integration} do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reconnected]])

      payload = %{
        credentials: %{url: "https://caldav.example.com", username: "bob", password: "bobpass"},
        calendars: [%{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"}]
      }

      assert {:error, :no_calendars_selected} =
               Reconnection.finalise_account_change(integration, payload, [])

      refute_received {[:tymeslot, :integration, :reconnected], ^ref, _, _}
    end

    test "persists new credentials and marks selected calendars", %{integration: integration} do
      payload = %{
        credentials: %{
          url: "https://caldav.new.example.com",
          username: "bob",
          password: "bobpass"
        },
        calendars: [
          %{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"},
          %{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"}
        ]
      }

      selected = ["/a/"]

      assert {:ok, updated} = Reconnection.finalise_account_change(integration, payload, selected)

      reloaded =
        CalendarIntegrationSchema
        |> Repo.get!(updated.id)
        |> CalendarIntegrationSchema.decrypt_credentials()

      assert reloaded.base_url == "https://caldav.new.example.com"
      assert reloaded.username == "bob"
      assert reloaded.calendar_paths == ["/a/"]
      assert Enum.find(reloaded.calendar_list, &(&1.path == "/a/")).selected == true
      assert Enum.find(reloaded.calendar_list, &(&1.path == "/b/")).selected == false
    end

    test "keeps each known calendar's blocking choice, whatever is selected now", %{
      integration: integration
    } do
      {:ok, integration} =
        integration
        |> Changeset.change(
          calendar_list: [
            %CalendarEntry{
              id: "/b/",
              path: "/b/",
              selected: true,
              blocks_availability: false
            }
          ]
        )
        |> Repo.update()

      payload = %{
        credentials: %{
          url: "https://caldav.new.example.com",
          username: "bob",
          password: "bobpass"
        },
        calendars: [
          %{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"},
          %{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"}
        ]
      }

      assert {:ok, updated} =
               Reconnection.finalise_account_change(integration, payload, ["/a/", "/b/"])

      list = Repo.get!(CalendarIntegrationSchema, updated.id).calendar_list
      assert Enum.find(list, &(&1.path == "/b/")).blocks_availability == false
      assert Enum.find(list, &(&1.path == "/a/")).blocks_availability == true
    end

    test "a booking calendar left unticked stays selected and blocking", %{
      integration: integration
    } do
      {:ok, integration} =
        integration
        |> Changeset.change(
          default_booking_calendar_id: "/a/",
          calendar_list: [
            %CalendarEntry{id: "/a/", path: "/a/", selected: true},
            %CalendarEntry{id: "/b/", path: "/b/", selected: true, blocks_availability: false}
          ]
        )
        |> Repo.update()

      Factory.insert(:meeting_type,
        user: Repo.get!(UserSchema, integration.user_id),
        calendar_integration_id: integration.id,
        target_calendar_id: "/b/"
      )

      payload = %{
        credentials: %{url: "https://caldav.example.com", username: "alice", password: "new"},
        calendars: [
          %{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"},
          %{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"},
          %{"id" => "/c/", "path" => "/c/", "name" => "C", "type" => "calendar"}
        ]
      }

      assert {:ok, updated} = Reconnection.finalise_account_change(integration, payload, ["/c/"])

      reloaded = Repo.get!(CalendarIntegrationSchema, updated.id)
      assert Enum.sort(reloaded.calendar_paths) == ["/a/", "/b/", "/c/"]

      for path <- ["/a/", "/b/"] do
        assert %{selected: true, blocks_availability: true} =
                 Enum.find(reloaded.calendar_list, &(&1.path == path))
      end
    end

    # With no booking calendar stored, bookings go to the first selected
    # writable path, which a reconnect can move to a calendar set to show.
    test "the calendar bookings move to when the first path vanishes is made to block", %{
      integration: integration
    } do
      {:ok, integration} =
        integration
        |> Changeset.change(
          default_booking_calendar_id: nil,
          calendar_paths: ["/a/", "/b/"],
          calendar_list: [
            %CalendarEntry{id: "/a/", path: "/a/", selected: true},
            %CalendarEntry{id: "/b/", path: "/b/", selected: true, blocks_availability: false}
          ]
        )
        |> Repo.update()

      payload = %{
        credentials: %{url: "https://caldav.example.com", username: "alice", password: "new"},
        calendars: [
          %{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"},
          %{"id" => "/c/", "path" => "/c/", "name" => "C", "type" => "calendar"}
        ]
      }

      assert {:ok, updated} = Reconnection.finalise_account_change(integration, payload, ["/b/"])

      reloaded = Repo.get!(CalendarIntegrationSchema, updated.id)
      assert CalendarPathResolver.resolve(reloaded) == "/b/"

      assert %{selected: true, blocks_availability: true} =
               Enum.find(reloaded.calendar_list, &(&1.path == "/b/"))
    end

    # The integration is read before the write takes the row lock; a choice
    # the owner made in between is the one the reconnect carries over.
    test "carries the blocking choices of the row as it stands, not as it was read", %{
      integration: integration
    } do
      {:ok, integration} =
        integration
        |> Changeset.change(
          default_booking_calendar_id: "/a/",
          calendar_list: [
            %CalendarEntry{id: "/a/", path: "/a/", selected: true},
            %CalendarEntry{id: "/b/", path: "/b/", selected: true}
          ]
        )
        |> Repo.update()

      {:ok, _updated} = Blocking.set(integration, "/b/", false)

      payload = %{
        credentials: %{url: "https://caldav.example.com", username: "alice", password: "new"},
        calendars: [
          %{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"},
          %{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"}
        ]
      }

      assert {:ok, updated} =
               Reconnection.finalise_account_change(integration, payload, ["/a/", "/b/"])

      list = Repo.get!(CalendarIntegrationSchema, updated.id).calendar_list
      assert %{selected: true, blocks_availability: false} = Enum.find(list, &(&1.path == "/b/"))
    end

    test "matches a selected path that differs only by percent-encoding", %{
      integration: integration
    } do
      payload = %{
        credentials: %{
          url: "https://caldav.new.example.com",
          username: "bob",
          password: "bobpass"
        },
        calendars: [
          %{
            "id" => "/cal/My%20Calendar/",
            "path" => "/cal/My%20Calendar/",
            "name" => "Mine",
            "type" => "calendar"
          }
        ]
      }

      assert {:ok, updated} =
               Reconnection.finalise_account_change(integration, payload, ["/cal/My Calendar/"])

      reloaded = Repo.get!(CalendarIntegrationSchema, updated.id)

      assert reloaded.calendar_paths == ["/cal/My%20Calendar/"]
    end

    test "refuses when no submitted path matches a discovered calendar", %{
      integration: integration
    } do
      payload = %{
        credentials: %{
          url: "https://caldav.new.example.com",
          username: "bob",
          password: "bobpass"
        },
        calendars: [
          %{"id" => "/a/", "path" => "/a/", "name" => "A", "type" => "calendar"}
        ]
      }

      # Persisting this would empty calendar_paths behind a success, leaving the
      # integration active and syncing nothing.
      assert {:error, :no_calendars_selected} =
               Reconnection.finalise_account_change(integration, payload, ["/gone/"])

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.calendar_paths == ["/calendars/alice/default/"]
    end
  end

  describe "reconnect_and_resume_for_user/4" do
    defp discovering(paths) do
      fn _provider, url, username, password ->
        {:ok,
         %{
           calendars:
             Enum.map(paths, &%{"id" => &1, "path" => &1, "name" => &1, "type" => "calendar"}),
           discovery_credentials: %{url: url, username: username, password: password}
         }}
      end
    end

    @new_credentials %{
      "url" => "https://caldav.example.com",
      "username" => "alice",
      "password" => "newpass"
    }

    test "a paused integration gets the new password, keeps its calendars and is switched back on" do
      integration = insert_decrypted_caldav_integration(%{is_active: false, needs_reauth: true})

      assert {:ok, resumed} =
               Reconnection.reconnect_and_resume_for_user(
                 integration.user_id,
                 integration.id,
                 @new_credentials,
                 session_token: recent_session_token(integration.user_id),
                 discover: discovering(["/calendars/alice/default/", "/calendars/alice/work/"])
               )

      assert resumed.is_active
      refute resumed.needs_reauth

      stored =
        CalendarIntegrationSchema
        |> Repo.get!(integration.id)
        |> CalendarIntegrationSchema.decrypt_credentials()

      assert stored.is_active
      assert stored.password == "newpass"
      assert stored.calendar_paths == ["/calendars/alice/default/"]
    end

    test "chooses every discovered calendar when none of the chosen ones is found" do
      integration = insert_decrypted_caldav_integration(%{is_active: false})

      assert {:ok, resumed} =
               Reconnection.reconnect_and_resume_for_user(
                 integration.user_id,
                 integration.id,
                 @new_credentials,
                 session_token: recent_session_token(integration.user_id),
                 discover: discovering(["/calendars/alice/home/"])
               )

      assert resumed.calendar_paths == ["/calendars/alice/home/"]
    end

    test "keeps the calendars an Exchange integration chose, which it keeps no paths for" do
      integration =
        insert_decrypted_caldav_integration(%{
          provider: "exchange",
          is_active: false,
          calendar_paths: [],
          calendar_list: [
            %{"id" => "cal-1", "path" => "cal-1", "name" => "Calendar", "selected" => true},
            %{"id" => "cal-2", "path" => "cal-2", "name" => "Holidays", "selected" => false}
          ]
        })

      assert {:ok, resumed} =
               Reconnection.reconnect_and_resume_for_user(
                 integration.user_id,
                 integration.id,
                 @new_credentials,
                 session_token: recent_session_token(integration.user_id),
                 discover: discovering(["cal-1", "cal-2"])
               )

      assert Enum.map(resumed.calendar_list, &{&1.id, &1.selected}) == [
               {"cal-1", true},
               {"cal-2", false}
             ]
    end

    test "refused credentials leave the integration paused" do
      integration = insert_decrypted_caldav_integration(%{is_active: false})

      assert {:error, :invalid_credentials} =
               Reconnection.reconnect_and_resume_for_user(
                 integration.user_id,
                 integration.id,
                 @new_credentials,
                 session_token: recent_session_token(integration.user_id),
                 discover: fn _provider, _url, _username, _password ->
                   {:error, {:auth, "Unauthorised"}}
                 end
               )

      refute Repo.get!(CalendarIntegrationSchema, integration.id).is_active
    end

    test "another host's integration is not found" do
      integration = insert_decrypted_caldav_integration(%{is_active: false})
      stranger = Factory.insert(:user)

      assert {:error, :not_found} =
               Reconnection.reconnect_and_resume_for_user(
                 stranger.id,
                 integration.id,
                 @new_credentials,
                 session_token: recent_session_token(stranger.id),
                 discover: discovering(["/calendars/alice/default/"])
               )
    end
  end

  defp insert_decrypted_caldav_integration(overrides) do
    {plaintext_username, overrides} = Map.pop(overrides, :username, "alice")
    {plaintext_password, overrides} = Map.pop(overrides, :password, "oldpass")

    base_attrs = %{
      provider: "caldav",
      base_url: "https://caldav.example.com",
      username_encrypted: Encryption.encrypt(plaintext_username),
      password_encrypted: Encryption.encrypt(plaintext_password),
      calendar_paths: ["/calendars/alice/default/"],
      calendar_list: [
        %{
          "id" => "/calendars/alice/default/",
          "path" => "/calendars/alice/default/",
          "name" => "Default",
          "type" => "calendar",
          "selected" => true
        }
      ],
      provider_account_id: "https://caldav.example.com||alice",
      is_active: true
    }

    attrs = Map.merge(base_attrs, overrides)

    :calendar_integration
    |> Factory.insert(attrs)
    |> CalendarIntegrationSchema.decrypt_credentials()
  end
end
