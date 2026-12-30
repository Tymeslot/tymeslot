defmodule Tymeslot.Config.RuntimeCloudronConfigTest do
  @moduledoc """
  Pins what `config/runtime.exs` makes of the variables Cloudron gives an app:
  its database and domain, which every install has, and the mail and sign-in
  addons, which an install may have.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :system_env

  alias Tymeslot.Test.ProductionConfig

  # Cloudron names neither PHX_HOST nor DATABASE_URL, which the Docker minimum
  # carries.
  @cloudron_env %{
    "DEPLOYMENT_TYPE" => "cloudron",
    "RELEASE_ROOT" => nil,
    "DATABASE_URL" => nil,
    "CLOUDRON_APP_DOMAIN" => "cal.example.com",
    "CLOUDRON_POSTGRESQL_URL" => "postgres://dbuser:dbpass@postgresql:5432/dbname",
    "CLOUDRON_POSTGRESQL_USERNAME" => "dbuser",
    "CLOUDRON_POSTGRESQL_PASSWORD" => "dbpass",
    "CLOUDRON_POSTGRESQL_HOST" => "postgresql",
    "CLOUDRON_POSTGRESQL_PORT" => "5432",
    "CLOUDRON_POSTGRESQL_DATABASE" => "dbname"
  }

  @mail_addon %{
    "CLOUDRON_MAIL_SMTP_SERVER" => "mail",
    "CLOUDRON_MAIL_SMTP_PORT" => "2525",
    "CLOUDRON_MAIL_SMTP_USERNAME" => "cal.app@example.com",
    "CLOUDRON_MAIL_SMTP_PASSWORD" => "mailpass",
    "CLOUDRON_MAIL_FROM" => "cal.app@example.com"
  }

  @oidc_addon %{
    "CLOUDRON_OIDC_CLIENT_ID" => "client",
    "CLOUDRON_OIDC_CLIENT_SECRET" => "secret",
    "CLOUDRON_OIDC_ISSUER" => "https://my.example.com",
    "CLOUDRON_OIDC_AUTH_ENDPOINT" => "https://my.example.com/openid/auth",
    "CLOUDRON_OIDC_TOKEN_ENDPOINT" => "https://my.example.com/openid/token",
    "CLOUDRON_OIDC_PROFILE_ENDPOINT" => "https://my.example.com/openid/me",
    "CLOUDRON_OIDC_PROVIDER_NAME" => "Example Cloudron"
  }

  setup do: ProductionConfig.restore_env_on_exit()

  defp cloudron_config(extra_env \\ %{}),
    do:
      @cloudron_env
      |> Map.merge(extra_env)
      |> ProductionConfig.runtime()
      |> Keyword.get(:tymeslot)

  describe "every install" do
    test "reaches the database Cloudron provides" do
      repo = cloudron_config()[Tymeslot.Repo]

      assert repo[:url] == "postgres://dbuser:dbpass@postgresql:5432/dbname"
      assert repo[:hostname] == "postgresql"
      assert repo[:database] == "dbname"
      assert repo[:username] == "dbuser"
      assert repo[:password] == "dbpass"
    end

    test "is served over https at the app's domain, and accepts sockets from there alone" do
      endpoint = cloudron_config()[TymeslotWeb.Endpoint]

      assert endpoint[:url] == [host: "cal.example.com", port: 443, scheme: "https"]
      assert endpoint[:check_origin] == ["https://cal.example.com", "http://cal.example.com"]
      assert cloudron_config()[:email][:domain] == "cal.example.com"
    end

    test "stays on https whatever the Docker address settings say" do
      endpoint =
        cloudron_config(%{
          "URL_SCHEME" => "http",
          "URL_PORT" => "8080",
          "WS_ALLOWED_ORIGINS" => "https://other.example.com"
        })[TymeslotWeb.Endpoint]

      assert endpoint[:url] == [host: "cal.example.com", port: 443, scheme: "https"]
      assert endpoint[:check_origin] == ["https://cal.example.com", "http://cal.example.com"]
    end

    test "has no single sign-on without the addon" do
      assert cloudron_config()[:social_auth][:oauth_enabled] == false
    end
  end

  describe "the mail addon" do
    @no_mail_settings %{
      "EMAIL_ADAPTER" => nil,
      "EMAIL_FROM_ADDRESS" => nil,
      "EMAIL_FROM_NAME" => nil
    }

    test "delivers email and names the sender when nothing else is configured" do
      config = @mail_addon |> Map.merge(@no_mail_settings) |> cloudron_config()

      mailer = config[Tymeslot.Mailer]
      assert mailer[:adapter] == Tymeslot.Mailer.SMTPAdapter
      assert mailer[:relay] == "mail"
      assert mailer[:port] == 2525
      assert mailer[:username] == "cal.app@example.com"
      assert mailer[:password] == "mailpass"

      assert config[:email][:from_email] == "cal.app@example.com"
      assert config[:email][:from_name] == "Tymeslot"
    end

    test "gives way to an email provider the operator chose" do
      config =
        cloudron_config(
          Map.merge(@mail_addon, %{
            "EMAIL_ADAPTER" => "smtp",
            "SMTP_HOST" => "smtp.example.com",
            "SMTP_USERNAME" => "user",
            "SMTP_PASSWORD" => "pass"
          })
        )

      assert config[Tymeslot.Mailer][:relay] == "smtp.example.com"
      assert config[:email][:from_email] == "noreply@example.com"
    end
  end

  describe "the sign-in addon" do
    test "switches single sign-on on with its own credentials and name" do
      config = cloudron_config(@oidc_addon)

      assert config[:social_auth][:oauth_enabled] == true

      provider = config[:oauth_provider]
      assert provider[:name] == "Example Cloudron"
      assert provider[:client_id] == "client"
      assert provider[:client_secret] == "secret"
      assert provider[:site] == "https://my.example.com"
      assert provider[:authorize_url] == "https://my.example.com/openid/auth"
      assert provider[:token_url] == "https://my.example.com/openid/token"
      assert provider[:userinfo_url] == "https://my.example.com/openid/me"
    end

    test "is left off by an operator who says so" do
      config = @oidc_addon |> Map.put("ENABLE_OAUTH_AUTH", "false") |> cloudron_config()

      assert config[:social_auth][:oauth_enabled] == false
    end
  end
end
