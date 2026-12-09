defmodule TymeslotWeb.Dashboard.VideoSettingsCompositionTest do
  @moduledoc """
  Composition tests for `TymeslotWeb.Dashboard.VideoSettingsComponent`
  and `TymeslotWeb.Components.Dashboard.Integrations.Video.EditVideoIntegrationModal`.

  The existing `video_settings_component_test.exs` covers happy-path
  rendering, toggle, and delete, but does not pin:

    * that a successful MiroTalk creation actually persists the `base_url`
      the user typed — the sanitise-merge regression that originally
      dropped Nextcloud's `base_url` silently (plan line 1842);
    * what happens when the organiser blanks the `api_key` field in the
      edit modal — the component must surface a form error without
      wiping the stored credential, so the integration keeps working
      until the user provides a replacement (plan line 1843);
    * what happens when the integration is deleted between the moment
      the edit modal is opened and the moment the user submits — the
      save must surface "Failed to update integration", not raise
      `Ecto.StaleEntryError`.

  Dropped from the plan with rationale:

    * "Provider changed while modal open → server-side rejects mismatch"
      — the edit form injects the original provider via a hidden field
      and the save handler overrides the `params["provider"]` with
      `integration.provider` before validation
      (`edit_video_integration_modal.ex:112`). The server cannot see a
      client-side mismatch, so there is no behaviour to assert beyond
      "the code does what it obviously does". Credo-flavour test.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :integrations
  @moduletag :video
  @moduletag :live

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory
  import Tymeslot.RateLimiterTestHelpers, only: [exhaust_limit!: 2]

  alias Plug.HTML
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Security.RateLimiter

  setup :verify_on_exit!

  setup :setup_dashboard_user

  describe "add_integration — sanitise-merge regression" do
    @tag :capture_log
    test "mirotalk creation persists the base_url the user typed", %{conn: conn} do
      # Video.create_integration probes the provider during creation;
      # stub the HTTP layer so the test does not hit the network.
      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: "{}"}}
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element("button[phx-click='setup_provider'][phx-value-provider='mirotalk']")
      |> render_click()

      typed_url = "https://miro.example.org"

      view
      |> form("#mirotalk-config-modal form", %{
        "integration" => %{
          "name" => "Team Room",
          "base_url" => typed_url,
          "api_key" => "super-secret-mirotalk-key"
        }
      })
      |> render_submit()

      assert render(view) =~ "Video integration added successfully"

      # If SanitizeMerge.merge/2 regresses back to `Map.merge/2` the
      # sanitised `""` would clobber the user's value and this row
      # would have `base_url == nil` instead of the URL — exactly the
      # Nextcloud-shaped bug the sanitiser pattern exists to prevent.
      persisted = Repo.one(VideoIntegrationSchema)
      assert persisted.base_url == typed_url
      assert persisted.name == "Team Room"
      assert persisted.provider == "mirotalk"
    end
  end

  describe "add_integration — connection-test rate limit" do
    @tag :capture_log
    test "shows the rate-limit refusal message when the connection-test bucket is exhausted",
         %{conn: conn, user: user} do
      # `Video.create_integration/3` draws its MiroTalk pre-check from the
      # same per-user bucket `Connection.probe/3` charges, so exhausting it
      # directly avoids stubbing the HTTP client for 20 successful probes.
      #
      # This lives here rather than in the `async: true`
      # `video_settings_component_test.exs` because the rate limiter's ETS
      # table is shared process-wide: an unrelated async test's
      # `RateLimiter.clear_all/0` (or its own bucket activity) racing with
      # this exhaustion loop made the assertion seed-dependent. This module
      # is `async: false` and clears the limiter in `setup`, so the bucket
      # this test drains cannot be perturbed by anything else.
      for _i <- 1..20 do
        :ok = RateLimiter.check_connection_test_rate_limit(:mirotalk, {:user, user.id})
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element("button[phx-click='setup_provider'][phx-value-provider='mirotalk']")
      |> render_click()

      html =
        view
        |> form("#mirotalk-config-modal form", %{
          "integration" => %{
            "name" => "Rate Limited MiroTalk",
            "base_url" => "https://miro.test",
            "api_key" => "secret-key-long-enough"
          }
        })
        |> render_submit()

      assert html =~ "reached the limit"
      refute html =~ "Video integration added successfully"
    end
  end

  describe "add_integration: integration-write rate limit" do
    @tag :capture_log
    test "a form the validator rejects leaves the write budget untouched", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element("button[phx-click='setup_provider'][phx-value-provider='mirotalk']")
      |> render_click()

      # More submissions than the write budget holds (30 per 30 minutes), each
      # blank-named and so refused by the validator before anything is written.
      for _i <- 1..35 do
        html =
          view
          |> form("#mirotalk-config-modal form", %{
            "integration" => %{
              "name" => "",
              "base_url" => "https://miro.test",
              "api_key" => "secret-key-long-enough"
            }
          })
          |> render_submit()

        refute html =~ "Video integration added successfully"
      end

      # The budget meters writes, and nothing above wrote anything: an organiser
      # correcting a typo must not be locked out of saving by their corrections.
      for _i <- 1..30 do
        assert :ok = RateLimiter.check(:integration_write, user.id)
      end

      assert {:error, :rate_limited, _message} =
               RateLimiter.check(:integration_write, user.id)
    end
  end

  describe "integration-write rate limit on card actions" do
    @tag :capture_log
    test "toggle_integration is refused and leaves the integration as it was", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration, user: user, provider: "mirotalk", is_active: true)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      refusal = exhaust_limit!(:integration_write, user.id)

      view
      |> element("#toggle-#{integration.id}")
      |> render_click()

      # The component forwards the flash to the LiveView, which renders it.
      html = render(view)
      assert html =~ HTML.html_escape(refusal)
      refute html =~ "Integration status updated"
      assert Repo.get!(VideoIntegrationSchema, integration.id).is_active
    end

    @tag :capture_log
    test "reconnect_integration is refused and does not redirect to the provider", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration, user: user, provider: "google_meet", is_active: true)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      refusal = exhaust_limit!(:integration_write, user.id)

      # A passing limit redirects to the provider, which `render_click/1`
      # returns as `{:error, {:redirect, _}}` rather than HTML.
      clicked =
        view
        |> element("button[phx-click='reconnect_integration'][phx-value-id='#{integration.id}']")
        |> render_click()

      assert clicked =~ "Reconnect"
      assert render(view) =~ HTML.html_escape(refusal)
    end

    @tag :capture_log
    test "add_integration is refused and creates nothing", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element("button[phx-click='setup_provider'][phx-value-provider='mirotalk']")
      |> render_click()

      refusal = exhaust_limit!(:integration_write, user.id)

      view
      |> form("#mirotalk-config-modal form", %{
        "integration" => %{
          "name" => "Blocked Room",
          "base_url" => "https://miro.test",
          "api_key" => "secret-key-long-enough"
        }
      })
      |> render_submit()

      html = render(view)
      assert html =~ HTML.html_escape(refusal)
      refute html =~ "Video integration added successfully"
      assert Repo.all(VideoIntegrationSchema) == []
    end
  end

  # The rendered flash HTML-escapes the limiter's apostrophe.
  describe "edit modal — credential preservation" do
    @tag :capture_log
    test "blanking the api_key surfaces an error without wiping the stored secret", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          name: "Team Room",
          base_url: "https://miro.example.org",
          api_key_encrypted: Encryption.encrypt("live-api-key-abcdef123456")
        )

      original_api_key_ciphertext = integration.api_key_encrypted

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element(
        "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
      )
      |> render_click()

      # Submit with the API key blanked; everything else valid.
      view
      |> form("#edit-video-integration-form", %{
        "integration" => %{
          "name" => "Team Room",
          "base_url" => "https://miro.example.org",
          "api_key" => ""
        }
      })
      |> render_submit()

      # The modal must surface a validation error so the user knows
      # why the save was rejected.
      assert render(view) =~ "API key is required"

      # The stored ciphertext must be untouched so the integration
      # keeps working on subsequent calls.
      fresh = Repo.get!(VideoIntegrationSchema, integration.id)
      assert fresh.api_key_encrypted == original_api_key_ciphertext
    end
  end

  describe "edit modal — custom meeting URL template syntax" do
    @tag :capture_log
    test "saving a malformed meeting ID placeholder is refused and keeps the stored link", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration,
          user: user,
          provider: "custom",
          name: "Per-booking Jitsi",
          base_url: nil,
          custom_meeting_url: "https://meet.jit.si/{{meeting_id}}",
          provider_account_id: "https://meet.jit.si/{{meeting_id}}"
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element(
        "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
      )
      |> render_click()

      view
      |> form("#edit-video-integration-form", %{
        "integration" => %{
          "name" => "Per-booking Jitsi",
          "custom_meeting_url" => "https://meet.jit.si/{{Meeting_ID}}"
        }
      })
      |> render_submit()

      assert has_element?(
               view,
               "#edit-video-integration-form .form-field-error",
               "Use lowercase: {{meeting_id}} not {{MEETING_ID}} or {{Meeting_Id}}"
             )

      assert Repo.get!(VideoIntegrationSchema, integration.id).custom_meeting_url ==
               "https://meet.jit.si/{{meeting_id}}"
    end
  end

  describe "edit modal — forged extra field" do
    @tag :capture_log
    test "an unrecognised extra param is dropped instead of crashing the save", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          name: "Team Room",
          base_url: "https://miro.example.org",
          api_key_encrypted: Encryption.encrypt("stored-test-api-key")
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element(
        "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
      )
      |> render_click()

      # `integration[zqx]` is not a field the edit form renders, so it can
      # only be crafted by an authenticated user editing the request over
      # the socket — `form/2` would refuse it as "no matching form field
      # found", so push the raw event directly at the modal's target
      # instead of going through the DOM-derived form helper. It must be
      # dropped rather than surviving as a string key alongside the
      # atom-keyed fields, which would raise `Ecto.CastError` on cast.
      view
      |> with_target("#edit-video-modal")
      |> render_submit("save", %{
        "integration" => %{
          "name" => "Team Room Renamed",
          "base_url" => "https://miro.example.org",
          "api_key" => "stored-test-api-key",
          "zqx" => "1"
        }
      })

      assert render(view) =~ "Integration updated successfully"
      assert Repo.get!(VideoIntegrationSchema, integration.id).name == "Team Room Renamed"
    end
  end

  describe "edit modal — the card follows the edit" do
    # Any re-render of the dashboard reloads the cards, and the first save's
    # success flash causes one, which hides a missed update on a first edit.
    # The second save's flash is the same message and changes nothing, so the
    # second name reaches the card only through what the dialog sends on
    # saving.
    test "each rename shows on the card at once, the second one included",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          name: "Team Room",
          base_url: "https://miro.example.org",
          api_key_encrypted: Encryption.encrypt("stored-test-api-key")
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      assert has_element?(view, "h2, h3", "Team Room")

      rename(view, integration, "Team Room Renamed")
      assert has_element?(view, "h2, h3", "Team Room Renamed")

      rename(view, integration, "Team Room Final")
      assert has_element?(view, "h2, h3", "Team Room Final")
      refute has_element?(view, "h2, h3", "Team Room Renamed")
    end
  end

  describe "edit modal — race with deletion" do
    @tag :capture_log
    test "save after the integration was deleted surfaces an error flash",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          name: "Team Room",
          base_url: "https://miro.example.org",
          api_key_encrypted: Encryption.encrypt("live-api-key-abcdef123456")
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element(
        "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
      )
      |> render_click()

      # Simulate the organiser deleting the integration from another
      # tab while this modal sat open. The save handler reads the row
      # by id+user_id before updating, so deletion must produce a
      # `:not_found` that surfaces cleanly — not an unhandled raise.
      Repo.delete!(integration)

      view
      |> form("#edit-video-integration-form", %{
        "integration" => %{
          "name" => "Updated Name",
          "base_url" => "https://miro.example.org",
          "api_key" => "brand-new-api-key-123456"
        }
      })
      |> render_submit()

      assert render(view) =~ "Failed to update integration"
    end
  end

  defp rename(view, integration, name) do
    view
    |> element(
      "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
    )
    |> render_click()

    view
    |> form("#edit-video-integration-form", %{
      "integration" => %{
        "name" => name,
        "base_url" => "https://miro.example.org",
        "api_key" => "stored-test-api-key"
      }
    })
    |> render_submit()

    refute has_element?(view, "#edit-video-integration-form")
  end
end
