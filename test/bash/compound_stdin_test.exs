defmodule Bash.CompoundStdinTest do
  use Bash.SessionCase, async: true

  alias Bash.Session

  defmodule StdinAPI do
    use Bash.Interop, namespace: "stdin"

    defbash cat(_args, _state) do
      {:ok, Enum.join(Bash.stream(:stdin))}
    end

    defbash first_line(_args, _state) do
      {:ok, Enum.take(Bash.stream(:stdin), 1)}
    end

    defbash ignore(args, _state) do
      {:ok, "ignored #{Enum.join(args, " ")}\n"}
    end
  end

  setup :start_session

  setup %{session: session} do
    :ok = Session.load_api(session, StdinAPI)
  end

  describe "functions receive stdin" do
    test "from a pipe, for the read builtin", %{session: session} do
      result = run_script(session, ~S[f() { read x; echo "got $x"; }; echo hi | f])
      assert get_stdout(result) == "got hi\n"
    end

    test "from a pipe, for an interop call", %{session: session} do
      result = run_script(session, ~S[f() { stdin.cat; }; echo hi | f])
      assert get_stdout(result) == "hi\n"
    end

    test "from a pipe, for an external command", %{session: session} do
      result = run_script(session, ~S[f() { cat; }; echo hi | f])
      assert get_stdout(result) == "hi\n"
    end

    test "from a here-string", %{session: session} do
      result = run_script(session, ~S[f() { stdin.cat; }; f <<< hi])
      assert get_stdout(result) == "hi\n"
    end

    test "from a heredoc", %{session: session} do
      result =
        run_script(session, """
        f() { cat; }
        f <<'EOF'
        heredoc body
        EOF
        """)

      assert get_stdout(result) == "heredoc body\n"
    end

    test "passed through to a nested function", %{session: session} do
      result = run_script(session, ~S[f() { stdin.cat; }; g() { f; }; echo nested | g])
      assert get_stdout(result) == "nested\n"
    end

    test "consumed in order by the commands in the body", %{session: session} do
      result =
        run_script(session, ~S"""
        f() { read a; read b; echo "$b,$a"; stdin.cat; }
        printf '1\n2\n3\n4\n' | f
        """)

      assert get_stdout(result) == "2,1\n3\n4\n"
    end

    test "left for later commands when an interop call doesn't read it", %{session: session} do
      result = run_script(session, ~S[f() { stdin.ignore x; stdin.cat; }; echo kept | f])
      assert get_stdout(result) == "ignored x\nkept\n"
    end

    test "only as much as an interop call reads", %{session: session} do
      result =
        run_script(session, ~S"""
        f() { stdin.first_line; echo "--"; stdin.cat; }
        printf 'a\nb\nc\n' | f
        """)

      assert get_stdout(result) == "a\n--\nb\nc\n"
    end

    test "output of the function can be piped onward", %{session: session} do
      result = run_script(session, ~S[f() { cat; }; echo onward | f | stdin.cat])
      assert get_stdout(result) == "onward\n"
    end
  end

  describe "command groups receive stdin" do
    test "from a pipe, for an external command", %{session: session} do
      result = run_script(session, ~S[echo hi | { cat; }])
      assert get_stdout(result) == "hi\n"
    end

    test "from a here-string, for an interop call", %{session: session} do
      result = run_script(session, ~S[{ stdin.cat; } <<< hi])
      assert get_stdout(result) == "hi\n"
    end
  end

  describe "while loop bodies" do
    test "interop calls in the body read the loop's remaining input", %{session: session} do
      result =
        run_script(session, ~S"""
        printf 'a\nb\nc\n' | while read l; do echo "line $l"; stdin.cat; done
        """)

      assert get_stdout(result) == "line a\nb\nc\n"
    end

    test "interop calls that don't read stdin leave the loop's input alone", %{
      session: session
    } do
      result =
        run_script(session, ~S"""
        printf 'a\nb\n' | while read l; do stdin.ignore "$l"; done
        """)

      assert get_stdout(result) == "ignored a\nignored b\n"
    end

    test "external commands in the body leave the loop's input alone", %{session: session} do
      result =
        run_script(session, ~S"""
        printf 'a\nb\n' | while read l; do /bin/echo "line $l"; done
        """)

      assert get_stdout(result) == "line a\nline b\n"
    end
  end
end
