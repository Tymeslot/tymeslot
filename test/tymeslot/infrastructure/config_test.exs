defmodule Tymeslot.Infrastructure.ConfigTest do
  use ExUnit.Case, async: true
  @moduletag :infrastructure

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Infrastructure.Config

  describe "flags" do
    test "registration_enabled? reads its key and defaults to on" do
      refute with_key(:registration_enabled, false, &Config.registration_enabled?/0)
      assert with_key(:registration_enabled, true, &Config.registration_enabled?/0)
      assert without_key(:registration_enabled, &Config.registration_enabled?/0)
    end

    test "password_auth_enabled? reads its key and defaults to on" do
      refute with_key(:password_auth_enabled, false, &Config.password_auth_enabled?/0)
      assert with_key(:password_auth_enabled, true, &Config.password_auth_enabled?/0)
      assert without_key(:password_auth_enabled, &Config.password_auth_enabled?/0)
    end

    test "enforce_legal_agreements? reads its key and defaults to off" do
      assert with_key(:enforce_legal_agreements, true, &Config.enforce_legal_agreements?/0)
      refute with_key(:enforce_legal_agreements, false, &Config.enforce_legal_agreements?/0)
      refute without_key(:enforce_legal_agreements, &Config.enforce_legal_agreements?/0)
    end

    test "logo_links_to_marketing? reads its key and defaults to off" do
      assert with_key(:logo_links_to_marketing, true, &Config.logo_links_to_marketing?/0)
      refute with_key(:logo_links_to_marketing, false, &Config.logo_links_to_marketing?/0)
      refute without_key(:logo_links_to_marketing, &Config.logo_links_to_marketing?/0)
    end

    test "site_home_path reads its key and defaults to the dashboard" do
      assert with_key(:site_home_path, "/elsewhere", &Config.site_home_path/0) == "/elsewhere"
      assert without_key(:site_home_path, &Config.site_home_path/0) == "/dashboard"
    end
  end

  describe "modules" do
    test "come from the configuration" do
      assert with_key(:email_service_module, SomeEmailService, &Config.email_service_module/0) ==
               SomeEmailService

      assert with_key(:user_queries_module, SomeQueries, &Config.user_queries_module/0) ==
               SomeQueries
    end

    test "default to the modules config/config.exs names" do
      # config/test.exs replaces the other three with mocks.
      assert Config.user_queries_module() == Tymeslot.Auth.UserQueries
    end

    test "raise when the configuration names none" do
      assert_raise ArgumentError, ~r/:google_calendar_api_module/, fn ->
        without_key(:google_calendar_api_module, &Config.google_calendar_api_module/0)
      end
    end
  end

  defp with_key(key, value, fun) do
    with_scoped_config(:tymeslot, key, value)
    fun.()
  end

  defp without_key(key, fun) do
    without_scoped_config(:tymeslot, key)
    fun.()
  end
end
