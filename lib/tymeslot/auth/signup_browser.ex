defmodule Tymeslot.Auth.SignupBrowser do
  @moduledoc """
  Ties an emailed sign-up link to the browser the sign-up was made in.

  Following such a link proves the mailbox and nothing else: anyone can type
  someone else's address into a sign-up form, choosing the password or the
  provider identity that will open the account. A link that also signed its
  reader in would put them in an account the person who filled in the form can
  still reach. So a link only does that in the browser the form was filled in.

  A browser is known by a random id kept in its session
  (`TymeslotWeb.Plugs.SignupBrowser`). The link carries the id's fingerprint,
  never the id, so reading the link does not let anyone pass for that browser.
  """

  alias Plug.Crypto
  alias Tymeslot.Security.Token

  @type id :: String.t()
  @type fingerprint :: String.t()

  @doc "A new browser id."
  @spec new_id() :: id()
  def new_id, do: Token.generate()

  @doc "The fingerprint a link carries for browser `id`; `nil` without one."
  @spec fingerprint(id() | nil) :: fingerprint() | nil
  def fingerprint(nil), do: nil
  def fingerprint(id) when is_binary(id), do: Token.hash_token(id)

  @doc """
  Whether `id` is the browser `fingerprint` was taken from. A link made
  without a browser matches none.
  """
  @spec same?(fingerprint() | nil, id() | nil) :: boolean()
  def same?(fingerprint, id) when is_binary(fingerprint) and is_binary(id),
    do: Crypto.secure_compare(fingerprint, fingerprint(id))

  def same?(_fingerprint, _id), do: false

  @doc """
  Adds browser `id`'s fingerprint to a random link `token`; unchanged without
  an id. The result is the link's token, stored hashed as a whole, so a
  fingerprint cannot be swapped for another.
  """
  @spec bind(String.t(), id() | nil) :: String.t()
  def bind(token, nil), do: token
  def bind(token, id), do: token <> "." <> fingerprint(id)

  @doc "Whether the link `token` was bound to browser `id` by `bind/2`."
  @spec bound_to?(String.t(), id() | nil) :: boolean()
  def bound_to?(token, id) do
    case String.split(token, ".", parts: 2) do
      [_token, fingerprint] -> same?(fingerprint, id)
      [_unbound] -> false
    end
  end
end
