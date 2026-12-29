Mix.install(
  [
    {:lynx, github: "josevalim/lynx", ref: "8003771a32767dddaf99633ef697c35e21d90fd9"}
  ],
  system_env: [{"ELAN_TOOLCHAIN", String.trim(File.read!(Path.join(__DIR__, "lean-toolchain")))}]
)

beam_dir = Path.join(__DIR__, "../tmp/verification")
File.mkdir_p!(beam_dir)

{:ok, _, _} =
  Kernel.ParallelCompiler.compile_to_path(
    [Path.expand("../lib/runic/runner/store/append.ex", __DIR__)],
    beam_dir,
    return_diagnostics: true
  )

Code.prepend_path(beam_dir)
ExUnit.start()

defmodule Runic.AppendProofTest do
  use ExUnit.Case
  use Lynx.Case
  alias Runic.Runner.Store.Append

  laws "conditional append" do
    law(fresh(g, h, id, digest),
      requires: is_integer(g),
      ensures:
        Append.decide(
          %Append{generation: g, expected_cursor: h, operation_id: id},
          digest,
          %{generation: g, cursor: h},
          nil
        ) === :commit,
      proof: ~LEAN"""
      cases g <;> simp [«fresh:requires/4»] at requires
      simp [«fresh:ensures/4», Elixir.Runic.Runner.Store.Append.«decide/4», Lynx.Term.getMapKeys,
        Erlang.erlang.«=:=/2»]
      """
    )

    law(stale(g, other, h, head, id, digest, receipt),
      requires: is_integer(g) and is_integer(other) and g != other,
      ensures:
        Append.decide(
          %Append{generation: g, expected_cursor: h, operation_id: id},
          digest,
          %{generation: other, cursor: head},
          receipt
        ) === {:error, :stale_generation},
      proof: ~LEAN"""
      cases g <;> simp [«stale:requires/7»] at requires
      cases other <;> simp at requires
      simp [«stale:ensures/7», Elixir.Runic.Runner.Store.Append.«decide/4», Lynx.Term.getMapKeys,
        Erlang.erlang.«=:=/2», requires]
      """
    )

    law(retry(g, h, head, id, digest, original),
      requires: is_integer(g),
      ensures:
        Append.decide(
          %Append{generation: g, expected_cursor: h, operation_id: id},
          digest,
          %{generation: g, cursor: head},
          {digest, original}
        ) === {:ok, original},
      proof: ~LEAN"""
      cases g <;> simp [«retry:requires/6»] at requires
      simp [«retry:ensures/6», Elixir.Runic.Runner.Store.Append.«decide/4», Lynx.Term.getMapKeys,
        Erlang.erlang.«=:=/2»]
      """
    )

    law(conflict(g, h, head, id, digest, prior, original),
      requires: is_integer(g) and prior !== digest,
      ensures:
        Append.decide(
          %Append{generation: g, expected_cursor: h, operation_id: id},
          digest,
          %{generation: g, cursor: head},
          {prior, original}
        ) === {:error, :operation_conflict},
      proof: ~LEAN"""
      cases g <;> simp [«conflict:requires/7»] at requires
      simp [Erlang.erlang.«=/=/2»] at requires
      simp [«conflict:ensures/7», Elixir.Runic.Runner.Store.Append.«decide/4», Lynx.Term.getMapKeys,
        Erlang.erlang.«=:=/2», requires]
      """
    )

    law(mismatch(g, h, head, id, digest),
      requires: is_integer(g) and head !== h,
      ensures:
        Append.decide(
          %Append{generation: g, expected_cursor: h, operation_id: id},
          digest,
          %{generation: g, cursor: head},
          nil
        ) === {:error, :sequence_mismatch},
      proof: ~LEAN"""
      cases g <;> simp [«mismatch:requires/5»] at requires
      simp [Erlang.erlang.«=/=/2»] at requires
      simp [«mismatch:ensures/5», Elixir.Runic.Runner.Store.Append.«decide/4», Lynx.Term.getMapKeys,
        Erlang.erlang.«=:=/2», requires]
      """
    )
  end
end
