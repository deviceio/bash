defmodule Bash.Builtin.AliasTest do
  use Bash.SessionCase, async: true
  setup :start_session

  describe "alias" do
    test "defines an alias and can print it", %{session: session} do
      run_script(session, "alias foo='echo bar'")
      result = run_script(session, "alias foo")
      assert result.exit_code == 0
      assert get_stdout(result) =~ "alias foo='echo bar'"
    end

    test "-p lists aliases", %{session: session} do
      run_script(session, "alias foo='echo test'")
      result = run_script(session, "alias -p")
      assert result.exit_code == 0
      assert get_stdout(result) =~ "alias foo='echo test'"
    end

    test "prints a specific alias definition", %{session: session} do
      run_script(session, "alias foo='echo test'")
      result = run_script(session, "alias foo")
      assert result.exit_code == 0
      assert get_stdout(result) =~ "foo"
      assert get_stdout(result) =~ "echo test"
    end

    test "errors for nonexistent alias", %{session: session} do
      result = run_script(session, "alias nonexistent")
      assert result.exit_code == 1
    end

    test "keeps every alias defined in one run", %{session: session} do
      run_script(session, "alias a=1; alias b=2; alias c=3; unalias b")
      result = run_script(session, "alias")
      assert get_stdout(result) == "alias a='1'\nalias c='3'\n"
    end

    test "keeps aliases defined after unalias -a in the same run", %{session: session} do
      run_script(session, "alias a=1")
      run_script(session, "alias b=2; unalias -a; alias c=3")
      result = run_script(session, "alias")
      assert get_stdout(result) == "alias c='3'\n"
    end
  end

  describe "alias expansion" do
    defmodule AliasAPI do
      use Bash.Interop, namespace: "aliasapi"

      defbash(hello(_args, _state), do: {:ok, "hello from elixir\n"})
    end

    test "doesn't happen unless expand_aliases is set", %{session: session} do
      result =
        run_script(session, """
        alias hi='echo hello'
        hi
        """)

      assert result.exit_code == 127
      assert get_stdout(result) == ""
    end

    test "replaces the command word when expand_aliases is set", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias hi='echo hello'
        hi
        """)

      assert result.exit_code == 0
      assert get_stdout(result) == "hello\n"
    end

    test "keeps the command's arguments", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias hi='echo hello'
        hi there "big world"
        """)

      assert get_stdout(result) == "hello there big world\n"
    end

    test "uses aliases defined in earlier runs of the session", %{session: session} do
      run_script(session, "shopt -s expand_aliases; alias hi='echo hello'")
      result = run_script(session, "hi")
      assert get_stdout(result) == "hello\n"
    end

    test "supports alias values with several commands", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias two='echo one; echo two'
        two three
        """)

      assert get_stdout(result) == "one\ntwo three\n"
    end

    test "supports alias values that are command groups", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias zz='{ echo 1; echo 2; }'
        zz
        """)

      assert get_stdout(result) == "1\n2\n"
    end

    test "doesn't expand an alias inside its own value", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias echo='echo X'
        echo y
        """)

      assert get_stdout(result) == "X y\n"
    end

    test "doesn't expand a quoted command word", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias hi='echo hello'
        'hi'
        """)

      assert result.exit_code == 127
    end

    test "stops after unalias", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias hi='echo hello'
        unalias hi
        hi
        """)

      assert result.exit_code == 127
    end

    test "works in pipelines and function bodies", %{session: session} do
      result =
        run_script(session, """
        shopt -s expand_aliases
        alias hi='echo hello'
        f() { hi from f; }
        hi | cat
        f
        """)

      assert get_stdout(result) == "hello\nhello from f\n"
    end

    test "checks the command policy against the expanded command" do
      {:ok, session} =
        Bash.Session.new(apis: [AliasAPI], command_policy: [commands: :no_external])

      {_status, result, _session} =
        Bash.run(
          """
          shopt -s expand_aliases
          alias hi=aliasapi.hello
          hi
          """,
          session
        )

      assert result.exit_code == 0
      assert Bash.stdout(result) == "hello from elixir\n"
    end
  end
end
