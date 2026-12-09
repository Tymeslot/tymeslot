defmodule Tymeslot.AppEnvTest do
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppEnv

  # A key no other test reads, set node-wide for this module.
  @key :app_env_test_value
  @unset_key :app_env_test_never_set

  setup_all do
    Application.put_env(:tymeslot, @key, :node_wide)
    on_exit(fn -> Application.delete_env(:tymeslot, @key) end)
  end

  defp outside_the_test(fun) do
    parent = self()
    spawn(fn -> send(parent, {:outside, fun.()}) end)
    assert_receive {:outside, result}
    result
  end

  describe "without an override" do
    test "reads as Application does" do
      assert AppEnv.get_env(:tymeslot, @key) == :node_wide
      assert AppEnv.fetch_env(:tymeslot, @key) == {:ok, :node_wide}
      assert AppEnv.fetch_env!(:tymeslot, @key) == :node_wide
      assert AppEnv.get_env(:tymeslot, @unset_key, :default) == :default
      assert AppEnv.fetch_env(:tymeslot, @unset_key) == :error
      assert_raise ArgumentError, fn -> AppEnv.fetch_env!(:tymeslot, @unset_key) end
    end
  end

  describe "with_scoped_config/3" do
    test "overrides the key for the test and the processes it starts" do
      with_scoped_config(:tymeslot, @key, :scoped)

      assert AppEnv.get_env(:tymeslot, @key) == :scoped
      assert AppEnv.fetch_env!(:tymeslot, @key) == :scoped
      assert Task.await(Task.async(fn -> AppEnv.get_env(:tymeslot, @key) end)) == :scoped
    end

    test "leaves the node-wide value, and every other test's read, alone" do
      with_scoped_config(:tymeslot, @key, :scoped)

      assert Application.get_env(:tymeslot, @key) == :node_wide
      assert outside_the_test(fn -> AppEnv.get_env(:tymeslot, @key) end) == :node_wide
    end

    test "overrides several keys at once, the later call winning" do
      with_scoped_config(:tymeslot, [{@key, :first}, {@unset_key, :set}])
      with_scoped_config(:tymeslot, @key, :second)

      assert AppEnv.get_env(:tymeslot, @key) == :second
      assert AppEnv.get_env(:tymeslot, @unset_key) == :set
    end

    test "fetch_node_env/2 reads past the override, to the value the node shares" do
      with_scoped_config(:tymeslot, @key, :scoped)

      assert AppEnv.fetch_node_env(:tymeslot, @key) == {:ok, :node_wide}
    end

    test "can override a key to nil" do
      with_scoped_config(:tymeslot, @key, nil)
      assert AppEnv.fetch_env(:tymeslot, @key) == {:ok, nil}
    end

    test "refuses a module-named key, which a library reads through Application" do
      assert_raise ArgumentError, ~r/library/, fn ->
        with_scoped_config(:tymeslot, Tymeslot.Mailer, adapter: :none)
      end
    end

    test "refuses an app other than :tymeslot" do
      assert_raise ArgumentError, ~r/:tymeslot only/, fn ->
        with_scoped_config(:swoosh, :api_client, false)
      end
    end
  end

  describe "without_scoped_config/2" do
    test "makes a set key read as unset for the test alone" do
      without_scoped_config(:tymeslot, @key)

      assert AppEnv.get_env(:tymeslot, @key, :default) == :default
      assert AppEnv.fetch_env(:tymeslot, @key) == :error
      assert_raise ArgumentError, fn -> AppEnv.fetch_env!(:tymeslot, @key) end
      assert outside_the_test(fn -> AppEnv.get_env(:tymeslot, @key) end) == :node_wide
    end
  end

  describe "with_scoped_system_env/1" do
    test "without an override, a variable reads as System does" do
      assert AppEnv.get_system_env("PATH") == System.fetch_env!("PATH")
      assert AppEnv.get_system_env("APP_ENV_TEST_NEVER_SET") == nil
    end

    test "overrides a variable for the test and the processes it starts, and no one else" do
      path = System.fetch_env!("PATH")
      with_scoped_system_env(%{"PATH" => "scoped"})

      assert AppEnv.get_system_env("PATH") == "scoped"
      assert Task.await(Task.async(fn -> AppEnv.get_system_env("PATH") end)) == "scoped"
      assert System.fetch_env!("PATH") == path
      assert outside_the_test(fn -> AppEnv.get_system_env("PATH") end) == path
    end

    test "makes a variable given as nil read as unset" do
      with_scoped_system_env(%{"PATH" => nil})

      assert AppEnv.get_system_env("PATH") == nil
    end

    test "keeps config overrides made before it" do
      with_scoped_config(:tymeslot, @key, :scoped)
      with_scoped_system_env(%{"PATH" => "scoped"})

      assert AppEnv.get_env(:tymeslot, @key) == :scoped
    end
  end
end
