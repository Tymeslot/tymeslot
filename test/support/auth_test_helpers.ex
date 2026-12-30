defmodule Tymeslot.AuthTestHelpers do
  @moduledoc """
  Helper functions for authentication tests.

  This module provides utilities for:
  - Logging in users in tests
  - Asserting authentication states
  - Creating OAuth users and states
  """

  import ExUnit.Assertions
  import Plug.Conn, only: [get_session: 2]

  alias Phoenix.ConnTest
  alias Plug.Conn
  alias Tymeslot.Factory
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.UserAuth

  @doc """
  Logs in a user for controller/LiveView tests.
  """
  @spec log_in_user(Conn.t(), term()) :: Conn.t()
  def log_in_user(conn, user) do
    assert {:ok, conn, _token} = UserAuth.create_session(conn, user)
    conn
  end

  @doc """
  Asserts that a user is logged in.
  """
  @spec assert_logged_in(Conn.t(), term()) :: term()
  def assert_logged_in(conn, user) do
    assert get_session(conn, :user_token)
    assert conn.assigns[:current_user]
    assert conn.assigns.current_user.id == user.id
  end

  @doc """
  Creates a valid OAuth state for testing.
  """
  @spec create_oauth_state(Conn.t()) :: Conn.t()
  def create_oauth_state(conn) do
    state = Base.url_encode64(:crypto.strong_rand_bytes(32))

    conn
    |> ConnTest.init_test_session(%{})
    |> Conn.put_session(:oauth_state, state)
    |> Map.put(:state, state)
  end

  @doc """
  Creates an OAuth user.
  """
  @spec create_oauth_user(String.t(), map()) :: term()
  def create_oauth_user(provider, attrs \\ %{}) do
    Factory.insert(
      :user,
      Map.merge(
        %{
          provider: provider,
          provider_uid: "oauth_#{System.unique_integer([:positive])}",
          email_verified: true,
          email_verified_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  @doc """
  Request options from an address no other test uses. The signup and login
  rate limits are kept per address in global state, so async tests sharing
  `%Plug.Conn{}`'s 127.0.0.1 count against one bucket and run each other
  out of attempts.
  """
  @spec isolated_request_opts() :: keyword()
  def isolated_request_opts do
    n = System.unique_integer([:positive])
    ip = {10, rem(div(n, 65_536), 256), rem(div(n, 256), 256), rem(n, 256)}
    ClientIP.request_opts(%Conn{remote_ip: ip})
  end
end
