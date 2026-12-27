defmodule Bash.AST.WhileLoop do
  @moduledoc """
  While or until loop.

  ## Examples

      # while [ condition ]; do body; done
      %WhileLoop{
        condition: %Command{name: "test", ...},
        body: [...],
        until: false
      }

      # until [ condition ]; do body; done
      %WhileLoop{
        condition: %Command{name: "test", ...},
        body: [...],
        until: true
      }
  """

  alias Bash.AST
  alias Bash.AST.Helpers
  alias Bash.AST.Redirect
  alias Bash.CommandResult
  alias Bash.Executor
  alias Bash.Filesystem
  alias Bash.Script
  alias Bash.Statement
  alias Bash.Telemetry

  @type t :: %__MODULE__{
          meta: AST.Meta.t(),
          condition: Statement.t(),
          body: [Statement.t()],
          until: boolean(),
          redirects: [Redirect.t()],
          # Execution results (nil before execution)
          exit_code: 0..255 | nil,
          state_updates: map(),
          iteration_count: non_neg_integer() | nil
        }

  defstruct [
    :meta,
    :condition,
    :body,
    until: false,
    redirects: [],
    # Execution results
    exit_code: nil,
    state_updates: %{},
    iteration_count: nil
  ]

  # Get exit code from the last loop iteration.
  @doc false
  @spec get_exit_code(t()) :: 0..255 | nil
  def get_exit_code(%__MODULE__{exit_code: exit_code}), do: exit_code

  # Get the number of times the loop was executed.
  @doc false
  @spec iteration_count(t()) :: non_neg_integer() | nil
  def iteration_count(%__MODULE__{iteration_count: count}), do: count

  # Execute while/until loop
  @max_loop_iterations 1_000_000

  # Execute a WhileLoop (handles both while and until via the :until flag)
  def execute(
        %__MODULE__{condition: condition, body: body, until: until_mode, redirects: redirects} =
          ast,
        stdin,
        session_state
      ) do
    started_at = DateTime.utc_now()

    loop_result =
      Telemetry.while_loop_span(until_mode, fn ->
        # Set up stdin device for input redirects (e.g., done < file) or piped stdin
        {stdin_session, stdin_cleanup} = setup_stdin_device(redirects, session_state, stdin)

        # Set up output redirects
        {loop_session_state, output_cleanup} =
          setup_loop_output_redirects(redirects, stdin_session)

        # Increment loop depth for break/continue validation
        current_depth = Map.get(loop_session_state, :loop_depth, 0)
        loop_session = Map.put(loop_session_state, :loop_depth, current_depth + 1)

        # Filter separators for execution (they're preserved in AST for formatting)
        executable_body = Helpers.executable_statements(body)

        result =
          execute_while_loop(condition, executable_body, until_mode, loop_session, %{}, 0, stdin)

        # Clean up redirect resources
        stdin_cleanup.()
        output_cleanup.()

        {iter_count, exit_code} = while_loop_telemetry_metadata(result)
        {result, %{iteration_count: iter_count, exit_code: exit_code}}
      end)

    completed_at = DateTime.utc_now()

    case loop_result do
      {:ok, result, updates, iter_count} ->
        executed_ast = %{
          ast
          | exit_code: result.exit_code,
            state_updates: updates,
            iteration_count: iter_count,
            meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
        }

        {:ok, executed_ast, updates}

      {:exit, result, updates, iter_count} ->
        executed_ast = %{
          ast
          | exit_code: result.exit_code,
            state_updates: updates,
            iteration_count: iter_count,
            meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
        }

        {:exit, executed_ast}

      {:break, _result, levels, updates, iter_count} ->
        executed_ast = %{
          ast
          | exit_code: 0,
            state_updates: updates,
            iteration_count: iter_count,
            meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
        }

        if levels > 1 do
          {:break, executed_ast, levels - 1}
        else
          {:ok, executed_ast, updates}
        end

      {:continue, _result, levels, updates, iter_count} ->
        executed_ast = %{
          ast
          | exit_code: 0,
            state_updates: updates,
            iteration_count: iter_count,
            meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
        }

        if levels > 1 do
          {:continue, executed_ast, levels - 1}
        else
          {:ok, executed_ast, updates}
        end

      {:return, result} ->
        {:return, result}

      {:error, result} ->
        executed_ast = %{
          ast
          | exit_code: result.exit_code || 1,
            state_updates: %{},
            iteration_count: 0,
            meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
        }

        {:error, executed_ast}
    end
  end

  defp while_loop_telemetry_metadata({:ok, result, _env_updates, iter_count}) do
    {iter_count, result.exit_code}
  end

  defp while_loop_telemetry_metadata({:exit, result, _env_updates, iter_count}) do
    {iter_count, result.exit_code}
  end

  defp while_loop_telemetry_metadata({:break, _result, _levels, _env_updates, iter_count}) do
    {iter_count, 0}
  end

  defp while_loop_telemetry_metadata({:continue, _result, _levels, _env_updates, iter_count}) do
    {iter_count, 0}
  end

  defp while_loop_telemetry_metadata({:return, result}) do
    {0, result.exit_code || 0}
  end

  defp while_loop_telemetry_metadata({:error, result}) do
    {0, result.exit_code || 1}
  end

  defp execute_while_loop(
         condition,
         body,
         until_mode,
         session_state,
         updates,
         iteration,
         effective_stdin
       ) do
    Executor.check_cancel(session_state)

    # Safety check to prevent infinite loops
    if iteration >= @max_loop_iterations do
      # Write error to stderr sink
      Bash.Sink.write_stderr(
        session_state,
        "loop: iteration limit exceeded (#{@max_loop_iterations})\n"
      )

      {:error, %CommandResult{exit_code: 1, error: :loop_limit_exceeded}}
    else
      condition_state =
        session_state
        |> Script.apply_updates_to_session(updates)
        |> Helpers.suppress_errexit()

      case Executor.execute(condition, condition_state, effective_stdin) do
        {:ok, result, cond_updates} ->
          evaluate_while_condition(
            result.exit_code,
            Script.merge_state_updates(updates, cond_updates),
            condition,
            body,
            until_mode,
            session_state,
            iteration,
            effective_stdin
          )

        {:ok, result} ->
          evaluate_while_condition(
            result.exit_code,
            updates,
            condition,
            body,
            until_mode,
            session_state,
            iteration,
            effective_stdin
          )

        {:error, result, cond_updates} ->
          evaluate_while_condition(
            result.exit_code || 1,
            Script.merge_state_updates(updates, cond_updates),
            condition,
            body,
            until_mode,
            session_state,
            iteration,
            effective_stdin
          )

        {:error, result} ->
          evaluate_while_condition(
            result.exit_code || 1,
            updates,
            condition,
            body,
            until_mode,
            session_state,
            iteration,
            effective_stdin
          )

        {:break, result, levels} ->
          {:break, result, levels, updates, iteration}

        {:continue, result, levels} ->
          {:continue, result, levels, updates, iteration}
      end
    end
  end

  defp evaluate_while_condition(
         exit_code,
         updates,
         condition,
         body,
         until_mode,
         session_state,
         iteration,
         effective_stdin
       ) do
    # For while: continue if exit_code == 0
    # For until: continue if exit_code != 0
    should_continue = if until_mode, do: exit_code != 0, else: exit_code == 0

    if should_continue do
      body_session = Script.apply_updates_to_session(session_state, updates)

      case Helpers.execute_loop_body(body, body_session, %{}) do
        {:ok, _result, body_updates} ->
          execute_while_loop(
            condition,
            body,
            until_mode,
            session_state,
            Script.merge_state_updates(updates, body_updates),
            iteration + 1,
            effective_stdin
          )

        {:break, result, levels, body_updates} ->
          {:break, result, levels, Script.merge_state_updates(updates, body_updates),
           iteration + 1}

        {:continue, result, levels, body_updates} ->
          updates = Script.merge_state_updates(updates, body_updates)

          if levels > 1 do
            {:continue, result, levels, updates, iteration + 1}
          else
            execute_while_loop(
              condition,
              body,
              until_mode,
              session_state,
              updates,
              iteration + 1,
              effective_stdin
            )
          end

        {:return, result} ->
          {:return, result}

        {:exit, result, body_updates} ->
          {:exit, result, Script.merge_state_updates(updates, body_updates), iteration + 1}

        {:error, result} ->
          {:error, result}
      end
    else
      {:ok, %CommandResult{exit_code: 0}, updates, iteration}
    end
  end

  # Set up stdin device for the while loop from input redirects (e.g., done < file)
  # or from piped stdin (e.g., echo "data" | while read line; do ...; done)
  # Opens a StringIO device that read builtin can consume line by line
  # Returns {modified_session_state, cleanup_fn}
  defp setup_stdin_device(redirects, session_state, stdin)
       when redirects in [nil, []] and is_binary(stdin) and stdin != "" do
    # Convert piped stdin to a StringIO device for line-by-line reading
    {:ok, device} = StringIO.open(stdin)
    new_session = Map.put(session_state, :stdin_device, device)
    cleanup_fn = fn -> StringIO.close(device) end
    {new_session, cleanup_fn}
  end

  defp setup_stdin_device(redirects, session_state, _stdin)
       when redirects in [nil, []] do
    {session_state, fn -> :ok end}
  end

  defp setup_stdin_device(redirects, session_state, _stdin) do
    # Find the last input redirect
    input_redirect =
      redirects
      |> Enum.filter(
        &match?(%AST.Redirect{direction: dir} when dir in [:input, :heredoc, :herestring], &1)
      )
      |> List.last()

    content =
      case input_redirect do
        nil ->
          nil

        %AST.Redirect{direction: :input, target: {:file, file_word}} ->
          # Read from file (including process substitution results via /dev/fd/N)
          file_path =
            file_word
            |> Bash.AST.Helpers.word_to_string(session_state)
            |> then(fn p ->
              if Path.type(p) == :relative,
                do: Path.join(session_state.working_dir, p),
                else: p
            end)

          case Filesystem.read(Filesystem.from_state(session_state), file_path) do
            {:ok, content} -> content
            {:error, _} -> nil
          end

        %AST.Redirect{
          direction: :heredoc,
          target: {:heredoc, heredoc_content, _delimiter, _strip_tabs}
        } ->
          to_string(heredoc_content)

        %AST.Redirect{direction: :herestring, target: {:word, word}} ->
          Bash.AST.Helpers.word_to_string(word, session_state) <> "\n"

        _ ->
          nil
      end

    if content do
      # Open a StringIO device for line-by-line reading
      {:ok, device} = StringIO.open(content)
      new_session = Map.put(session_state, :stdin_device, device)
      cleanup_fn = fn -> StringIO.close(device) end
      {new_session, cleanup_fn}
    else
      {session_state, fn -> :ok end}
    end
  end

  # Set up output redirects for the while loop
  defp setup_loop_output_redirects(redirects, session_state)
       when redirects in [nil, []] do
    {session_state, fn -> :ok end}
  end

  defp setup_loop_output_redirects(_redirects, session_state) do
    # Output redirects on while loops are less common
    # For now, pass through unchanged - can be enhanced to handle output redirects
    {session_state, fn -> :ok end}
  end

  alias Bash.AST.Formatter

  # Convert to Bash string with formatting context.
  @doc false
  def to_bash(
        %__MODULE__{until: until, condition: condition, body: body, redirects: redirects},
        %Formatter{} = fmt
      ) do
    indent = Formatter.current_indent(fmt)
    inner_fmt = Formatter.indent(fmt)
    keyword = if until, do: "until", else: "while"
    body_str = Formatter.serialize_body(body, inner_fmt)
    redirects_str = serialize_redirects(redirects)

    "#{keyword} #{Formatter.to_bash(condition, fmt)}; do\n#{body_str}\n#{indent}done#{redirects_str}"
  end

  defp serialize_redirects([]), do: ""
  defp serialize_redirects(nil), do: ""

  defp serialize_redirects(redirects) do
    " " <> Enum.map_join(redirects, " ", &to_string/1)
  end

  defimpl String.Chars do
    alias Bash.AST.Formatter

    def to_string(%Bash.AST.WhileLoop{} = while_loop) do
      Bash.AST.WhileLoop.to_bash(while_loop, Formatter.new())
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%{until: until, exit_code: exit_code}, opts) do
      kind = if until, do: "until", else: "while"
      base = concat(["#While{", color(kind, :atom, opts), "}"])

      if exit_code do
        concat([base, " => ", color("#{exit_code}", :number, opts)])
      else
        base
      end
    end
  end
end
