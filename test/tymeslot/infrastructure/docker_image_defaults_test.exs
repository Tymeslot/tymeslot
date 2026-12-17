defmodule Tymeslot.Infrastructure.DockerImageDefaultsTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Infrastructure.DockerImageDefaults

  @moduletag :infrastructure

  @root Path.expand("../../..", __DIR__)

  test "fills in what the operator left out or blank, and nothing else" do
    env = %{
      "TYMESLOT_DOCKER_IMAGE" => "true",
      "PHX_HOST" => "cal.example.com",
      "EMAIL_ADAPTER" => " ",
      "EMAIL_FROM_NAME" => "Acme"
    }

    assert DockerImageDefaults.missing(env) == %{
             "EMAIL_ADAPTER" => "test",
             "EMAIL_FROM_ADDRESS" => "hello@localhost",
             "DATABASE_POOL_SIZE" => "10"
           }
  end

  test "supplies nothing outside the image" do
    assert DockerImageDefaults.missing(%{"DEPLOYMENT_TYPE" => "docker"}) == %{}
  end

  # The slim image is the stage the default one is built on, so setting the
  # marker there covers both.
  test "both Docker images carry the marker, and Railway's does not" do
    [_builder, slim_stage] =
      "Dockerfile.docker" |> read() |> String.split(" AS release-slim\n", parts: 2)

    [slim_stage, _default_stage] = String.split(slim_stage, "FROM release-slim AS release\n")

    assert slim_stage =~ ~r/^(ENV)?\s+TYMESLOT_DOCKER_IMAGE=true\b/m
    refute read("Dockerfile.railway") =~ "TYMESLOT_DOCKER_IMAGE"
  end

  defp read(name), do: File.read!(Path.join(@root, name))
end
