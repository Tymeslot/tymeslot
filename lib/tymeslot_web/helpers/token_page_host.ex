defmodule TymeslotWeb.Helpers.TokenPageHost do
  @moduledoc """
  What a guest's token page (a seat's, a guest reply's) takes from the host of
  the meeting it is about: the form of address its text is in
  (`Tymeslot.Profiles.GuestAddress`) and the legal links in its footer.
  """

  import Plug.Conn, only: [assign: 3]

  alias Tymeslot.AddressForm
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress

  @doc """
  Sets the host's form of address for the request and assigns `:legal_links`.
  Call it before building any of the page's text, a title or flash included.
  Without a host (`nil`, a token that resolved to no meeting) both are the
  instance's defaults.
  """
  @spec put(Plug.Conn.t(), integer() | nil) :: Plug.Conn.t()
  def put(conn, host_user_id) do
    profile = host_user_id && Profiles.get_profile(host_user_id)
    AddressForm.put(GuestAddress.of_profile(profile))

    assign(conn, :legal_links, Profiles.public_legal_links(profile))
  end
end
