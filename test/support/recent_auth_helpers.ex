defmodule Tymeslot.RecentAuthHelpers do
  @moduledoc """
  The proof of a recent sign-in that changes guarded by
  `Tymeslot.Auth.RecentAuth` need (custom sender, calendar and video
  connections, webhook, Slack and Telegram destinations), for tests that
  call those context functions directly.

  Imported by `Tymeslot.DataCase`. LiveView tests need none of this: a conn
  signed in with `log_in_user/2` already carries a session that has just
  authenticated.
  """

  import Ecto.Query, only: [from: 2]

  alias Tymeslot.Auth.{Session, UserSessionSchema}
  alias Tymeslot.Repo

  @doc "The token of a session `user` signed in to just now."
  @spec recent_session_token(%{id: pos_integer()} | pos_integer()) :: String.t()
  def recent_session_token(%{id: user_id}), do: recent_session_token(user_id)

  def recent_session_token(user_id) when is_integer(user_id) do
    {:ok, token} = Session.create_session(user_id)
    token
  end

  @doc """
  The options a guarded context function takes, carrying a session `user`
  signed in to just now: `[session_token: token]`.
  """
  @spec recent_auth(%{id: pos_integer()} | pos_integer()) :: keyword()
  def recent_auth(user), do: [session_token: recent_session_token(user)]

  @doc """
  Moves the last authentication of every session `user` holds `minutes`
  into the past (an hour by default, well beyond the window), as if they
  had signed in that long ago. The sessions stay valid.
  """
  @spec age_sessions(%{id: pos_integer()} | pos_integer(), pos_integer()) :: :ok
  def age_sessions(user, minutes \\ 60)

  def age_sessions(%{id: user_id}, minutes), do: age_sessions(user_id, minutes)

  def age_sessions(user_id, minutes) when is_integer(user_id) do
    at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.truncate(:second)

    Repo.update_all(from(s in UserSessionSchema, where: s.user_id == ^user_id),
      set: [authenticated_at: at]
    )

    :ok
  end
end
