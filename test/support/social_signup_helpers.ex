defmodule Tymeslot.Test.SocialSignupHelpers do
  @moduledoc """
  The steps of a social sign-up that follow the provider's callback
  (`Tymeslot.Test.OAuthProviderStub.sign_in/3`): the complete-registration
  form, and the link emailed to an address typed into it.
  """

  import Phoenix.ConnTest

  alias Oban.Testing
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @endpoint TymeslotWeb.Endpoint

  @doc """
  Posts the complete-registration form from the conn the callback left, with
  `email` typed into it, or without one when the provider supplied it.
  """
  @spec complete(Plug.Conn.t(), String.t() | nil) :: Plug.Conn.t()
  def complete(conn, email \\ nil) do
    auth = if email, do: %{"email" => email}, else: %{}

    conn
    |> recycle()
    |> post("/auth/complete", %{"auth" => auth, "profile" => %{"full_name" => "Test User"}})
  end

  @doc """
  The token in the newest sign-up confirmation link sent to `email`, or nil.
  """
  @spec confirmation_link(String.t()) :: String.t() | nil
  def confirmation_link(email) do
    jobs =
      Testing.all_enqueued(Repo,
        worker: EmailWorker,
        args: %{"action" => "send_social_signup_confirmation", "email" => email}
      )

    case jobs do
      [] ->
        nil

      [job | _older] ->
        {:ok, url} = LinkArg.fetch(job.args, "confirm_url")
        url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    end
  end
end
