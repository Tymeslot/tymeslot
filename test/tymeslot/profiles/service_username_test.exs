defmodule Tymeslot.Profiles.ServiceUsernameTest do
  @moduledoc """
  A username names the sender of its host's booking emails, so a new one may
  not pass for the instance's own support desk, in any spelling or language.
  No operator setting waives that, and a username held before its word was
  listed keeps working.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :profiles

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.Settings
  alias Tymeslot.Profiles.Usernames

  setup do
    %{profile: insert(:profile, username: "service-sarah")}
  end

  test "look-alikes and misspellings of a service word are reserved", %{profile: profile} do
    usernames = ~w(supp0rt suport supprt sup-port sup_port adm1n adm-in secur1ty b1lling he1pdesk)

    assert not_reserved(profile, usernames) == []
  end

  test "service words are reserved in the interface's languages", %{profile: profile} do
    usernames =
      ~w(helpdesk official hilfe kundenservice assistance ayuda soporte suporte ajuda
         supporto assistenza wsparcie pomoc podpora klantenservice pidtrymka)

    assert not_reserved(profile, usernames) == []
  end

  test "names made only of service words are reserved", %{profile: profile} do
    usernames =
      ~w(support-team team-support official-billing-help security_team admin-supp0rt
         equipo-soporte equipa-suporte zespol-wsparcie squadra-supporto)

    assert not_reserved(profile, usernames) == []
  end

  test "the names a help desk goes by are reserved", %{profile: profile} do
    usernames =
      ~w(support-desk supportdesk help-center helpcenter support-centre customer-care
         customercare account-support login-support verify-support staff)

    assert not_reserved(profile, usernames) == []
  end

  test "a number beside a service word frees none of them", %{profile: profile} do
    usernames = ~w(support-2 support24 support-team-7 admin-support-2 2-support)

    assert not_reserved(profile, usernames) == []
  end

  test "ordinary names holding a service word are free", %{profile: profile} do
    usernames =
      ~w(anna-support-coach teamwork team-anna supportive helpful-hanna helen-hilfe-berlin
         adminton-club contact-lens-shop security-guard-joe stanford rupport sopporter
         anna-care home-care-berlin desk-yoga anna-2 studio-24 2024-tours carey stafford)

    assert Enum.reject(usernames, &(Profiles.username_status(profile, &1) == :ok)) == []
  end

  test "turning brand protection off frees none of them", %{profile: profile} do
    with_scoped_config(:tymeslot, :reserve_brand_usernames, false)

    assert not_reserved(profile, ~w(supp0rt helpdesk support-team)) == []
    assert {:error, "This username is reserved"} = Profiles.change_username(profile, "supp0rt")
  end

  test "an operator cannot grant one", %{profile: profile} do
    assert {:error, "This username is reserved"} = Usernames.grant(profile, "helpdesk")
    assert Profiles.get_profile(profile.user_id).username == "service-sarah"
  end

  test "a username held before its word was listed is kept when the profile is saved" do
    profile = insert(:profile, username: "suporte", full_name: "Ana")

    assert {:ok, saved} =
             Settings.update_basic_settings(profile, %{
               "full_name" => "Ana Maria",
               "username" => "suporte"
             })

    assert saved.full_name == "Ana Maria"
    assert Profiles.get_profile(profile.user_id).username == "suporte"
    assert Profiles.username_status(saved, "suporte") == :unchanged
  end

  defp not_reserved(profile, usernames),
    do: Enum.reject(usernames, &(Profiles.username_status(profile, &1) == :reserved))
end
