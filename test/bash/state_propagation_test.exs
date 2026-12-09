defmodule Bash.StatePropagationTest do
  @moduledoc """
  State changed inside a compound command stays changed after it, as in Bash,
  except inside a subshell. Expected outputs come from Bash 5.3.
  """
  use ExUnit.Case, async: true

  @containers [
    chain: "true && X",
    group: "{ X; }",
    if: "if true; then X; fi",
    for: "for _i in 1; do X; done",
    c_for: "for ((_i = 0; _i < 1; _i++)); do X; done",
    while: "while true; do X; break; done",
    until: "until false; do X; break; done",
    case: "case a in a) X;; esac",
    function: "f() { X; }; f",
    nested: "if true; then { true && X; }; fi"
  ]

  @changes [
    shopt: {"shopt -s extglob", "shopt -q extglob && echo on || echo off", "on\n"},
    set_o: {"set -o noglob", "[[ $- == *f* ]] && echo on || echo off", "on\n"},
    alias: {"alias x=y", "alias x 2>/dev/null || echo lost", "alias x='y'\n"},
    function_definition: {"g() { echo g-ran; }", "g 2>/dev/null || echo lost", "g-ran\n"},
    trap: {"trap 'echo trapped' EXIT", "true", "trapped\n"},
    positional_params: {"set -- p q", ~S|echo "$#"|, "2\n"},
    cd: {"cd /tmp", "pwd", "/tmp\n"},
    variable: {"v=1", ~S|echo "v=$v"|, "v=1\n"}
  ]

  @subshell_expected [
    shopt: "off\n",
    set_o: "off\n",
    alias: "lost\n",
    function_definition: "lost\n",
    positional_params: "0\n",
    cd: "/\n",
    variable: "v=\n"
  ]

  defp run(script) do
    {:ok, session} = Bash.Session.new(working_dir: "/")
    {_status, result, _session} = Bash.run(script, session)
    Bash.stdout(result)
  end

  for {container, template} <- @containers, {change, {command, check, expected}} <- @changes do
    expected =
      if {container, change} == {:function, :positional_params}, do: "0\n", else: expected

    @script String.replace(template, "X", command) <> "\n" <> check
    @expected expected
    test "#{change} set inside #{container} is kept: #{@script}" do
      assert run(@script) == @expected
    end
  end

  for {container, template} <- @containers, container not in [:chain, :function] do
    @script String.replace(template, "X", ~S|false; echo "status=$?"|)
    test "$? is updated between statements inside #{container}: #{@script}" do
      assert run(@script) == "status=1\n"
    end
  end

  test "$? is updated between statements inside a function" do
    assert run(~S|f() { false; echo "status=$?"; }; f|) == "status=1\n"
  end

  describe "a failing && chain inside a body" do
    test "doesn't end a group, function or loop body" do
      assert run(~S|{ true && false; echo "group=$?"; }|) == "group=1\n"
      assert run(~S|f() { true && false; echo "function=$?"; }; f|) == "function=1\n"
      assert run(~S|for i in 1; do true && false; echo "for=$?"; done|) == "for=1\n"

      assert run(~S|while true; do true && false; echo "while=$?"; break; done|) ==
               "while=1\n"
    end

    test "ends the body and the script under set -e" do
      assert run(~S|set -e; { true && false; echo body; }; echo after|) == ""
      assert run(~S|set -e; f() { true && false; echo body; }; f; echo after|) == ""
      assert run(~S|set -e; for i in 1; do true && false; echo body; done; echo after|) == ""
    end

    test "doesn't trigger set -e when it short-circuits" do
      assert run(~S|set -e; { false && true; echo reached; }|) == "reached\n"
    end
  end

  for {change, expected} <- @subshell_expected do
    {command, check, _} = Keyword.fetch!(@changes, change)
    @script "( #{command} )\n#{check}"
    @expected expected
    test "#{change} set inside a subshell is not kept: #{@script}" do
      assert run(@script) == @expected
    end
  end
end
