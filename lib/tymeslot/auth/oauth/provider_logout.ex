defmodule Tymeslot.Auth.OAuth.ProviderLogout do
  @moduledoc """
  Signing out at the identity provider as well as in Tymeslot (OpenID Connect
  RP-Initiated Logout), for sessions started with the generic OAuth/OIDC
  provider when the operator has set its logout URL (`OAUTH_LOGOUT_URL`).

  A session remembers the provider it was started with and the ID token the
  provider issued for it. Signing out sends the browser to the logout URL:

    * with an ID token, carrying `id_token_hint`, `client_id` and
      `post_logout_redirect_uri`, so the provider knows whose session to end,
      need not ask, and can send the visitor back;
    * without one (a provider that is not OIDC, a sign-up finished after the
      callback, or a session whose row is gone), as the operator wrote it. A
      return address is left out: providers may refuse one that no ID token
      vouches for, which would leave the visitor on an error page, still
      signed in there.
  """

  alias Tymeslot.Auth.OAuth.Client
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Auth.UserSessionQueries

  # The ID token travels in the logout URL, and web servers commonly refuse a
  # request line over 8 KB. A longer token (one listing many groups, say) is
  # not kept, so signing out uses the plain logout URL.
  @max_id_token_bytes 6_000

  @typedoc "What a session row keeps about the provider sign-in that started it."
  @type sign_in :: %{
          sign_in_provider: Providers.provider() | nil,
          oauth_id_token: String.t() | nil
        }

  @doc """
  What to keep on a session started with `provider`, or with no provider when
  `nil`. The ID token holds personal details, so it is kept only when signing
  out will use it.
  """
  @spec sign_in(Providers.provider() | nil, String.t() | nil) :: sign_in()
  def sign_in(provider, id_token) do
    %{
      sign_in_provider: provider,
      oauth_id_token: if(keep_id_token?(provider, id_token), do: id_token)
    }
  end

  defp keep_id_token?(provider, id_token) do
    is_binary(id_token) and byte_size(id_token) <= @max_id_token_bytes and
      Providers.logout_url(provider) != nil
  end

  @doc """
  Where to send the browser to end the provider session behind the session
  `token` names, or `nil` when there is nothing to end there. The provider
  sends the visitor back to `return_url`.

  An expired session counts: the provider's own may well outlast it, and
  whoever presses Sign out on a page left open expects both to end. Its row, or
  the browser's token for it, may be gone by then, so the browser also
  remembers the `provider` it signed in with, which decides without a row.

  Read it before the session is deleted.
  """
  @spec url(String.t() | nil, Providers.provider() | nil, String.t()) :: String.t() | nil
  def url(token, provider, return_url) do
    case find_session(token) do
      nil -> Client.logout_url(provider, nil, return_url)
      session -> Client.logout_url(session.sign_in_provider, session.oauth_id_token, return_url)
    end
  end

  defp find_session(nil), do: nil
  defp find_session(token), do: UserSessionQueries.get_session_by_token(token)
end
