defmodule TymeslotWeb.E2E.InvitationSocialSignInTest do
  @moduledoc """
  Accepting an invitation with the generic sign-in provider, in Chrome.

  The provider button is a form post, and Chrome checks the CSP
  `form-action` directive on every redirect that follows a form post, which
  no controller test can observe. The provider here lives on another origin
  than the app (`127.0.0.1` against the endpoint's `localhost`), as an
  operator's identity provider does, and is listed nowhere in the CSP.
  """

  use TymeslotWeb.BrowserCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :e2e
  @moduletag :auth
  @moduletag sync: :browser

  import Tymeslot.ConfigTestHelpers, only: [with_config: 3]
  import Tymeslot.Test.OAuthProviderStub, only: [setup_providers_node_wide: 1]

  alias Tymeslot.Auth.Invitations
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Endpoint

  setup :setup_providers_node_wide

  setup do
    with_config(:tymeslot, :enable_admin_ui, true)
    port = URI.parse(Endpoint.url()).port
    provider_origin = "http://127.0.0.1:#{port}"

    # The authorise URL is a page of this same server, reached through the
    # other origin, so the browser has somewhere real to arrive.
    with_config(:tymeslot, :oauth_provider,
      client_id: "sso-client",
      client_secret: "sso-secret",
      site: provider_origin,
      authorize_url: "/healthcheck",
      token_url: "/token",
      userinfo_url: "/userinfo"
    )

    admin = insert(:user, is_admin: true)
    {:ok, invitee} = Invitations.invite(admin, "invitee@example.com")
    {:ok, path: invitation_path(invitee), provider_origin: provider_origin}
  end

  test "the invitee who picks the generic provider reaches the provider", %{
    conn: conn,
    path: path,
    provider_origin: provider_origin
  } do
    conn =
      conn
      |> visit(path)
      |> click("form[action='#{path}/oauth'] button")
      |> assert_path("/healthcheck")

    assert evaluate_script(conn, "return window.location.origin;") == provider_origin
  end

  defp invitation_path(invitee) do
    job =
      Enum.find(
        all_enqueued(worker: EmailWorker),
        &(&1.args["action"] == "send_account_invitation" and &1.args["user_id"] == invitee.id)
      )

    {:ok, url} = LinkArg.fetch(job.args, "invitation_url")
    URI.parse(url).path
  end
end
