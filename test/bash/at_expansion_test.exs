defmodule Bash.AtExpansionTest do
  use Bash.SessionCase, async: true

  setup :start_session

  defp stdout(session, script), do: session |> run_script(script) |> get_stdout()

  describe ~S|quoted "$@"| do
    test "expands to one word per positional parameter", %{session: session} do
      assert stdout(session, ~S|set -- -r "a b"; printf "<%s>" "$@"|) == "<-r><a b>"
    end

    test "passes arguments through a function unchanged", %{session: session} do
      assert stdout(session, ~S|f() { printf "<%s>" "$@"; }; f -r "a b"|) == "<-r><a b>"
    end

    test "joins a prefix to the first word and a suffix to the last", %{session: session} do
      assert stdout(session, ~S|set -- 1 "2 3"; printf "<%s>" "a$@b"|) == "<a1><2 3b>"
    end

    test "joins unquoted text around a quoted $@", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; printf "<%s>" pre"$@"post|) == "<prea><b cpost>"
    end

    test "is the same as quoted ${@}", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; printf "<%s>" "${@}"|) == "<a><b c>"
    end

    test "expands to no words when there are no parameters", %{session: session} do
      assert stdout(session, ~S|set --; f() { echo "n=$#"; }; f "$@"|) == "n=0\n"
    end

    test "keeps a word with other text when there are no parameters", %{session: session} do
      assert stdout(session, ~S|set --; f() { echo "n=$#"; }; f "x$@"|) == "n=1\n"
      assert stdout(session, ~S|set --; f() { echo "n=$#"; }; f "$@" ""|) == "n=1\n"
    end

    test "gives one for-loop item per parameter", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; for w in "$@"; do printf "<%s>" "$w"; done|) ==
               "<a><b c>"
    end

    test "gives one array element per parameter", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; arr=("$@"); echo "${#arr[@]}:${arr[1]}"|) ==
               "2:b c\n"
    end
  end

  describe ~S|quoted "${arr[@]}"| do
    test "expands to one word per element", %{session: session} do
      assert stdout(session, ~S|a=(x "y z"); printf "<%s>" "${a[@]}"|) == "<x><y z>"
    end

    test "expands to no words for an empty array", %{session: session} do
      assert stdout(session, ~S|a=(); f() { echo "n=$#"; }; f "${a[@]}"|) == "n=0\n"
    end

    test ~S|"${!arr[@]}" expands to one word per index|, %{session: session} do
      assert stdout(session, ~S|a=(x y); printf "<%s>" "${!a[@]}"|) == "<0><1>"
    end

    test ~S|"${!arr[@]}" keeps associative keys with spaces whole|, %{session: session} do
      assert stdout(session, ~S"""
             declare -A aa=([one]=1 ["t w"]=2)
             for k in "${!aa[@]}"; do printf "<%s>" "$k"; done
             """) in ["<one><t w>", "<t w><one>"]
    end
  end

  describe "existing expansions keep working" do
    test ~S|quoted "$*" joins the parameters into one word|, %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; printf "<%s>" "$*"|) == "<a b c>"
    end

    test "unquoted $@ is word-split", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; printf "<%s>" $@|) == "<a><b><c>"
    end

    test "for-loop items are split only when unquoted", %{session: session} do
      assert stdout(session, ~S|for w in "a b" c; do printf "<%s>" "$w"; done|) == "<a b><c>"
    end

    test "for-loop items get brace expansion", %{session: session} do
      assert stdout(session, ~S|for i in {1..3}; do printf "<%s>" "$i"; done|) == "<1><2><3>"
    end

    test "a for loop without a word list uses the parameters", %{session: session} do
      assert stdout(session, ~S|set -- a "b c"; for w; do printf "<%s>" "$w"; done|) ==
               "<a><b c>"
    end

    test "array elements are split only when unquoted", %{session: session} do
      assert stdout(session, ~S|x="a b"; arr=($x); echo "${#arr[@]}"|) == "2\n"
      assert stdout(session, ~S|arr=({1..3} "x y"); echo "${#arr[@]}:${arr[3]}"|) == "4:x y\n"
    end
  end
end
