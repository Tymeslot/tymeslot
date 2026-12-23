defmodule Tymeslot.Integrations.Calendar.Google.CalendarAPITest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Mox

  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Endpoint

  setup :verify_on_exit!

  describe "list_calendars/1" do
    test "returns list of calendars when successful" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, headers, _opts ->
        assert url =~ "https://www.googleapis.com/calendar/v3/users/me/calendarList?"

        assert Enum.any?(headers, fn {k, v} ->
                 String.downcase(k) == "authorization" and v == "Bearer valid_token"
               end)

        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "items" => [%{"id" => "primary", "summary" => "Primary Calendar"}]
             })
         }}
      end)

      assert {:ok, [%{"id" => "primary"}]} = CalendarAPI.list_calendars(integration)
    end

    # A calendar missing from the list is taken for deleted and deselected.
    test "reads every page of a long list" do
      expect(Tymeslot.HTTPClientMock, :request, 2, fn :get, url, _body, _headers, _opts ->
        assert query(url)["maxResults"] == "250"

        case query(url)["pageToken"] do
          nil -> page([%{"id" => "first"}], "page-2")
          "page-2" -> page([%{"id" => "second"}, %{"id" => "third"}], nil)
        end
      end)

      assert {:ok, [%{"id" => "first"}, %{"id" => "second"}, %{"id" => "third"}]} =
               CalendarAPI.list_calendars(google_integration())
    end

    test "answers an error, never a partial list, when a later page fails" do
      expect(Tymeslot.HTTPClientMock, :request, 2, fn :get, url, _body, _headers, _opts ->
        case query(url)["pageToken"] do
          nil -> page([%{"id" => "first"}], "page-2")
          "page-2" -> {:ok, %Req.Response{status: 403, body: "{}"}}
        end
      end)

      assert {:error, _type, _message} = CalendarAPI.list_calendars(google_integration())
    end

    test "refuses a list that never ends" do
      stub(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        page([%{"id" => "again"}], "next")
      end)

      assert {:error, :too_many_pages, _message} =
               CalendarAPI.list_calendars(google_integration())
    end

    defp google_integration do
      insert(:calendar_integration,
        user: insert(:user),
        provider: "google",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )
    end

    defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    defp page(items, next_page_token) do
      body = Jason.encode!(%{"items" => items, "nextPageToken" => next_page_token})
      {:ok, %Req.Response{status: 200, body: body}}
    end

    test "handles unauthorized error and returns error atom" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("expired_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401}}
      end)

      assert {:error, :unauthorized, _message} = CalendarAPI.list_calendars(integration)
    end
  end

  describe "list_events/4" do
    test "fetches events for a specific calendar and date range" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
        assert String.starts_with?(
                 url,
                 "https://www.googleapis.com/calendar/v3/calendars/test-cal/events"
               )

        assert String.contains?(
                 url,
                 "timeMin=" <> URI.encode_www_form(DateTime.to_iso8601(start_time))
               )

        assert String.contains?(
                 url,
                 "timeMax=" <> URI.encode_www_form(DateTime.to_iso8601(end_time))
               )

        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "items" => [%{"id" => "event1", "summary" => "Meeting"}]
             })
         }}
      end)

      assert {:ok, [%{"id" => "event1"}]} =
               CalendarAPI.list_events(integration, "test-cal", start_time, end_time)
    end
  end

  describe "create_event/3" do
    test "sends correct payload to Google API" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "New Meeting",
        start_time: DateTime.utc_now(),
        end_time: DateTime.add(DateTime.utc_now(), 3600),
        timezone: "UTC"
      }

      expect(Tymeslot.HTTPClientMock, :request, fn :post, url, body, _headers, _opts ->
        assert url ==
                 "https://www.googleapis.com/calendar/v3/calendars/primary/events?sendUpdates=none"

        decoded_body = Jason.decode!(body)
        assert decoded_body["summary"] == "New Meeting"

        assert decoded_body["source"] == %{
                 "title" => "Tymeslot",
                 "url" => Endpoint.url()
               }

        assert decoded_body["extendedProperties"] == %{
                 "private" => %{"createdBy" => "tymeslot"}
               }

        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"id" => "new_google_id"})
         }}
      end)

      assert {:ok, %{"id" => "new_google_id"}} =
               CalendarAPI.create_event(integration, "primary", event_data)
    end

    test "writes a new series' excluded occurrences after its rule" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Standup",
        start_time: ~U[2026-11-02 09:00:00Z],
        end_time: ~U[2026-11-02 09:15:00Z],
        recurrence_rule: "FREQ=WEEKLY;COUNT=4",
        recurrence_exceptions: [~U[2026-11-09 09:00:00Z]]
      }

      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
        assert Jason.decode!(body)["recurrence"] == [
                 "RRULE:FREQ=WEEKLY;COUNT=4",
                 "EXDATE:20261109T090000Z"
               ]

        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => "series_id"})}}
      end)

      assert {:ok, %{"id" => "series_id"}} =
               CalendarAPI.create_event(integration, "primary", event_data)
    end

    test "returns Meet URL immediately when entryPoints are populated in the create response" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Meet sync",
        start_time: ~U[2026-05-01 10:00:00Z],
        end_time: ~U[2026-05-01 11:00:00Z],
        conference_data: %{
          createRequest: %{requestId: "req1", conferenceSolutionKey: %{type: "hangoutsMeet"}}
        }
      }

      # Only one HTTP request — no follow-up GET needed
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "id" => "event-abc",
               "conferenceData" => %{
                 "entryPoints" => [
                   %{"entryPointType" => "video", "uri" => "https://meet.google.com/abc-defg"}
                 ]
               }
             })
         }}
      end)

      assert {:ok, response} = CalendarAPI.create_event(integration, "primary", event_data)

      assert get_in(response, ["conferenceData", "entryPoints"]) == [
               %{"entryPointType" => "video", "uri" => "https://meet.google.com/abc-defg"}
             ]
    end

    test "issues a follow-up GET when createRequest is pending and returns populated entryPoints" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Pending Meet sync",
        start_time: ~U[2026-05-01 10:00:00Z],
        end_time: ~U[2026-05-01 11:00:00Z],
        conference_data: %{
          createRequest: %{requestId: "req2", conferenceSolutionKey: %{type: "hangoutsMeet"}}
        }
      }

      pending_body =
        Jason.encode!(%{
          "id" => "event-pending",
          "conferenceData" => %{
            "createRequest" => %{
              "requestId" => "req2",
              "status" => %{"statusCode" => "pending"}
            }
          }
        })

      resolved_body =
        Jason.encode!(%{
          "id" => "event-pending",
          "conferenceData" => %{
            "createRequest" => %{
              "requestId" => "req2",
              "status" => %{"statusCode" => "success"}
            },
            "entryPoints" => [
              %{"entryPointType" => "video", "uri" => "https://meet.google.com/pending-resolved"}
            ]
          }
        })

      # POST returns pending; follow-up GET returns resolved — two HTTP calls total
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: pending_body}}
      end)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: resolved_body}}
      end)

      assert {:ok, response} = CalendarAPI.create_event(integration, "primary", event_data)

      assert get_in(response, ["conferenceData", "entryPoints"]) == [
               %{
                 "entryPointType" => "video",
                 "uri" => "https://meet.google.com/pending-resolved"
               }
             ]
    end

    test "returns the original pending response when follow-up GET is still pending" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Still pending Meet",
        start_time: ~U[2026-05-01 10:00:00Z],
        end_time: ~U[2026-05-01 11:00:00Z],
        conference_data: %{
          createRequest: %{requestId: "req3", conferenceSolutionKey: %{type: "hangoutsMeet"}}
        }
      }

      still_pending_body =
        Jason.encode!(%{
          "id" => "event-still-pending",
          "conferenceData" => %{
            "createRequest" => %{
              "requestId" => "req3",
              "status" => %{"statusCode" => "pending"}
            }
          }
        })

      # Both POST and follow-up GET return the pending state
      expect(Tymeslot.HTTPClientMock, :request, 2, fn _method, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: still_pending_body}}
      end)

      assert {:ok, response} = CalendarAPI.create_event(integration, "primary", event_data)
      # entryPoints absent — finalise/3 will surface :no_meet_url
      assert is_nil(get_in(response, ["conferenceData", "entryPoints"]))
    end
  end

  describe "update_event/4" do
    test "PUT body of a booking update includes extendedProperties and source fingerprint" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Updated Meeting",
        start_time: DateTime.utc_now(),
        end_time: DateTime.add(DateTime.utc_now(), 3600),
        timezone: "UTC"
      }

      expect(Tymeslot.HTTPClientMock, :request, fn :put, url, body, _headers, _opts ->
        assert String.contains?(url, "/calendars/primary/events/")
        decoded_body = Jason.decode!(body)
        assert decoded_body["summary"] == "Updated Meeting"

        assert decoded_body["source"] == %{
                 "title" => "Tymeslot",
                 "url" => Endpoint.url()
               }

        assert decoded_body["extendedProperties"] == %{
                 "private" => %{"createdBy" => "tymeslot"}
               }

        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"id" => "event-abc"})
         }}
      end)

      assert {:ok, %{"id" => "event-abc"}} =
               CalendarAPI.update_event(integration, "primary", "event-abc", event_data)
    end

    test "PUT body of an event someone else made carries no fingerprint" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      event_data = %{
        summary: "Renamed",
        start_time: DateTime.utc_now(),
        end_time: DateTime.add(DateTime.utc_now(), 3600),
        timezone: "UTC",
        created_by_tymeslot: false
      }

      expect(Tymeslot.HTTPClientMock, :request, fn :put, _url, body, _headers, _opts ->
        decoded_body = Jason.decode!(body)
        assert decoded_body["summary"] == "Renamed"
        refute Map.has_key?(decoded_body, "extendedProperties")
        refute Map.has_key?(decoded_body, "source")

        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => "event-abc"})}}
      end)

      assert {:ok, %{"id" => "event-abc"}} =
               CalendarAPI.update_event(integration, "primary", "event-abc", event_data)
    end
  end

  describe "patch_event_colour/4" do
    setup do
      integration =
        insert(:calendar_integration,
          user: insert(:user),
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      %{integration: integration}
    end

    test "patches the colorId of a palette colour alone", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :patch, _url, body, _headers, _opts ->
        assert Jason.decode!(body) == %{"colorId" => "11"}
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => "event-abc"})}}
      end)

      assert {:ok, _event} =
               CalendarAPI.patch_event_colour(integration, "primary", "event-abc", "tomato")
    end

    test "a nil colour patches colorId to null, the calendar's colour", %{
      integration: integration
    } do
      expect(Tymeslot.HTTPClientMock, :request, fn :patch, _url, body, _headers, _opts ->
        assert Jason.decode!(body) == %{"colorId" => nil}
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => "event-abc"})}}
      end)

      assert {:ok, _event} =
               CalendarAPI.patch_event_colour(integration, "primary", "event-abc", nil)
    end

    test "an unrecognised colour sends nothing", %{integration: integration} do
      assert :ok = CalendarAPI.patch_event_colour(integration, "primary", "event-abc", "#ff00ff")
    end
  end

  describe "refresh_token/1" do
    setup do
      with_scoped_config(:tymeslot, :google_oauth, client_id: "client", client_secret: "secret")

      integration =
        insert(:calendar_integration,
          user: insert(:user),
          provider: "google",
          refresh_token_encrypted: Encryption.encrypt("old_refresh_token")
        )

      %{integration: integration}
    end

    test "calls Google token endpoint and returns new tokens", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, url, body, _headers, _opts ->
        assert url == "https://oauth2.googleapis.com/token"
        assert String.contains?(body, "grant_type=refresh_token")
        assert String.contains?(body, "refresh_token=old_refresh_token")

        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "access_token" => "new_access_token",
               "refresh_token" => "new_refresh_token",
               "expires_in" => 3600
             })
         }}
      end)

      assert {:ok, {"new_access_token", "new_refresh_token", %DateTime{}}} =
               CalendarAPI.refresh_token(integration)
    end

    # The body is where the OAuth error code lives; the health check can only
    # tell a revoked grant from other refusals if the code survives into the
    # message.
    test "keeps the OAuth error code from a 400 response in the message", %{
      integration: integration
    } do
      expect(Tymeslot.HTTPClientMock, :request, fn :post,
                                                   "https://oauth2.googleapis.com/token",
                                                   _body,
                                                   _headers,
                                                   _opts ->
        {:ok, %Req.Response{status: 400, body: ~s({"error":"invalid_grant"})}}
      end)

      assert {:error, :unauthorized, "Token refresh failed: invalid_grant"} =
               CalendarAPI.refresh_token(integration)
    end

    # Google answers a rejected client registration with a 401, not a 400.
    # Reported as a network error it would be retried eight times and the
    # owner never told.
    test "keeps the OAuth error code from a 401 response in the message", %{
      integration: integration
    } do
      expect(Tymeslot.HTTPClientMock, :request, fn :post,
                                                   "https://oauth2.googleapis.com/token",
                                                   _body,
                                                   _headers,
                                                   _opts ->
        {:ok, %Req.Response{status: 401, body: ~s({"error":"invalid_client"})}}
      end)

      assert {:error, :unauthorized, "Token refresh failed: invalid_client"} =
               CalendarAPI.refresh_token(integration)
    end

    # A Google `invalid_grant` outage produces one of these lines per probe, all
    # identical, so the failure has to name its own integration: the health
    # check sweeps in a batch and several land in the same second.
    test "logs the integration and user behind a failed refresh", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 400, body: ~s({"error":"invalid_grant"})}}
      end)

      LogCapture.attach(scope: :test)

      assert {:error, :unauthorized, _message} = CalendarAPI.refresh_token(integration)

      meta = LogCapture.user_metadata(LogCapture.await_log("OAuth token refresh failed"))

      assert meta[:integration_id] == integration.id
      assert meta[:user_id] == integration.user_id
      assert meta[:provider] == :google
    end
  end

  # Google's holiday calendar ids carry a `#`, which left as it is in a URL
  # ends the path: the request then goes to another calendar and answers 404.
  describe "provider ids with reserved characters" do
    @holiday_id "en.uk#holiday@group.v.calendar.google.com"
    @encoded_holiday_id "en.uk%23holiday%40group.v.calendar.google.com"
    @base "https://www.googleapis.com/calendar/v3"

    setup do
      integration =
        insert(:calendar_integration,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      %{integration: integration}
    end

    test "list_events/4 reads a holiday calendar by its whole id", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
        assert %URI{path: "/calendar/v3/calendars/" <> @encoded_holiday_id <> "/events"} =
                 URI.parse(url)

        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"items" => []})}}
      end)

      now = DateTime.utc_now()

      assert {:ok, []} =
               CalendarAPI.list_events(integration, @holiday_id, now, DateTime.add(now, 3600))
    end

    test "create_event/3 writes to a holiday calendar by its whole id", %{
      integration: integration
    } do
      expect(Tymeslot.HTTPClientMock, :request, fn :post, url, _body, _headers, _opts ->
        assert url == "#{@base}/calendars/#{@encoded_holiday_id}/events?sendUpdates=none"
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => "created"})}}
      end)

      event_data = %{
        summary: "Meeting",
        start_time: DateTime.utc_now(),
        end_time: DateTime.add(DateTime.utc_now(), 3600),
        timezone: "UTC"
      }

      assert {:ok, %{"id" => "created"}} =
               CalendarAPI.create_event(integration, @holiday_id, event_data)
    end

    test "delete_event/3 keeps a `/` inside the calendar id", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url == "#{@base}/calendars/team%2Fshared/events/abc123?sendUpdates=none"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = CalendarAPI.delete_event(integration, "team/shared", "abc123")
    end

    # A delete is the one write Google notifies attendees of by default, so a
    # cancelled booking reached its guest twice: Google's notice and Tymeslot's.
    test "delete_event/3 tells Google not to mail the attendees", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert %{"sendUpdates" => "none"} =
                 url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = CalendarAPI.delete_event(integration, "primary", "abc123")
    end
  end
end
