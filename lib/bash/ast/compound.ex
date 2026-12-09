defmodule Bash.AST.Compound do
  @moduledoc """
  Compound statement: subshell or command group.

  ## Examples

      # (cd /tmp && ls)  - subshell
      %Compound{
        kind: :subshell,
        statements: [...]
      }

      # { cd /tmp && ls; }  - group (current shell)
      %Compound{
        kind: :group,
        statements: [...]
      }

      # cmd1; cmd2; cmd3 - sequential
      %Compound{
        statements: [
          %Command{name: "cmd1", ...},
          %Command{name: "cmd2", ...}
        ]
      }

      # cmd1 && cmd2 || cmd3 - operand
      %Compound{
        statements: [
          %Command{name: "cmd1", ...},
          {:operator, :&&}
          %Command{name: "cmd2", ...},
          {:operator, :||}
          %Command{name: "cmd3", ...}
        ]
      }

      # cmd1 & cmd2 & - operand
      %Compound{
        statements: [
          %Command{name: "cmd1", ...},
          {:operator, :bg},
          %Command{name: "cmd2", ...},
          {:operator, :bg}
        ]
      }
  """

  alias Bash.AST
  alias Bash.AST.Helpers
  alias Bash.CommandResult
  alias Bash.Executor
  alias Bash.Script
  alias Bash.Sink
  @type kind :: :subshell | :group | :operand | :sequential

  @type t :: %__MODULE__{
          meta: AST.Meta.t(),
          kind: kind(),
          statements: [Statement.t()],
          redirects: [Redirect.t()],
          # Execution results (nil before execution)
          exit_code: 0..255 | nil,
          state_updates: map()
        }

  defstruct [
    :meta,
    :kind,
    :statements,
    redirects: [],
    # Execution results
    exit_code: nil,
    state_updates: %{}
  ]

  # Get exit code from the last evaluated statement.
  @doc false
  @spec get_exit_code(t()) :: 0..255 | nil
  def get_exit_code(%__MODULE__{statements: statements}) do
    statements
    |> Enum.reject(&operator?/1)
    |> Enum.filter(&evaluated?/1)
    |> List.last()
    |> case do
      nil -> nil
      stmt -> Map.get(stmt, :exit_code)
    end
  end

  # Filter to only evaluated statements (no operators, only statements with evaluated: true).
  @doc false
  @spec evaluated_statements(t()) :: [map()]
  def evaluated_statements(%__MODULE__{statements: statements}) do
    statements
    |> Enum.reject(&operator?/1)
    |> Enum.filter(&evaluated?/1)
  end

  # Check if an item is an operator tuple
  defp operator?({:operator, _}), do: true
  defp operator?(_), do: false

  # Check if a statement has been evaluated
  defp evaluated?(%{meta: %AST.Meta{evaluated: true}}), do: true
  defp evaluated?(_), do: false

  def execute(%__MODULE__{kind: :operand, statements: statements}, _stdin, session_state) do
    # Filter separators for execution (they're preserved in AST for formatting)
    statements = Helpers.executable_statements(statements)

    # Check if the compound ends with a background operator
    # If so, return a :background tuple for the Session to handle
    case List.pop_at(statements, -1) do
      {{:operator, :bg}, statements} ->
        # Remove trailing :bg and return signal for Session to background this
        statements = build_foreground_ast(statements)
        {:background, statements, session_state}

      _ ->
        # Execute compound command with && and || operators normally
        # statements is: [cmd1, {:operator, :and}, cmd2, {:operator, :or}, cmd3, ...]
        execute_compound_operand(statements, session_state, %{})
    end
  end

  # Subshell: ( commands )
  # Executes in an isolated copy of session state - env/cwd changes don't affect parent
  # Note: We DON'T spawn a child GenServer to avoid nested GenServer.call deadlock.
  # Instead, we execute directly with a copy of state and discard the updates.
  def execute(
        %__MODULE__{kind: :subshell, statements: statements, redirects: redirects},
        stdin,
        session_state
      ) do
    # Create an isolated copy of session state for subshell execution
    # Per bash behavior: inherit env_vars, working_dir, functions, options
    # Do NOT inherit: aliases, hash table
    subshell_state = %{
      session_state
      | aliases: %{},
        hash: %{}
    }

    # If we have piped stdin, set up a StringIO device for the read builtin
    {stdin_session, stdin_cleanup} = Helpers.setup_stdin_device(stdin, subshell_state)

    # Apply output redirects to sinks
    {redirect_session, redirect_cleanup, redirect_error} =
      AST.Command.setup_output_redirect_sinks(redirects, stdin_session)

    if redirect_error do
      Sink.write_stderr(session_state, redirect_error)
      {:error, %CommandResult{exit_code: 1, error: :redirect_error}}
    else
      try do
        # Execute the body and get result, but discard the state updates (isolation)
        case Helpers.execute_body(statements, redirect_session, %{}) do
          {:ok, result, _discarded_env_updates} ->
            {:ok, result}

          {:exit, result, _discarded_env_updates} ->
            {:error, result}

          {:exit, result} ->
            {:error, result}

          {:exec, _result} = exec ->
            exec

          {:error, result} ->
            {:error, result}

          {:break, result, level} ->
            {:break, result, level}

          {:continue, result, level} ->
            {:continue, result, level}

          {:return, result} ->
            {:return, result}
        end
      after
        redirect_cleanup.()
        stdin_cleanup.()
      end
    end
  end

  # Command group: { commands; }
  # Executes in current session - env/cwd changes persist
  def execute(
        %__MODULE__{kind: :group, statements: statements, redirects: redirects},
        stdin,
        session_state
      ) do
    # If we have piped stdin, set up a StringIO device for the read builtin
    {stdin_session, stdin_cleanup} = Helpers.setup_stdin_device(stdin, session_state)

    try do
      # Apply output redirects to sinks (e.g., { cmd; } > /dev/null 2>&1)
      {redirect_session, redirect_cleanup, redirect_error} =
        AST.Command.setup_output_redirect_sinks(redirects, stdin_session)

      if redirect_error do
        Sink.write_stderr(session_state, redirect_error)
        {:error, %CommandResult{exit_code: 1, error: :redirect_error}}
      else
        try do
          # Apply input redirects (heredoc, herestring, file redirect)
          effective_stdin = AST.Command.process_input_redirects(redirects, redirect_session, nil)

          # If input redirect produced stdin, set up a device for read builtin
          {input_session, input_cleanup} =
            Helpers.setup_stdin_device(effective_stdin, redirect_session)

          try do
            Helpers.execute_body(statements, input_session, %{})
          after
            input_cleanup.()
          end
        after
          redirect_cleanup.()
        end
      end
    after
      stdin_cleanup.()
    end
  end

  # Sequential: cmd1; cmd2; cmd3
  # Executes statements in order in current session - env/cwd changes persist
  def execute(%__MODULE__{kind: :sequential, statements: statements}, _stdin, session_state) do
    # Execute statements in current session, accumulating env updates
    Helpers.execute_body(statements, session_state, %{})
  end

  # Build AST for foreground execution from compound statements
  # If there's just one statement, return it directly
  # Otherwise, rebuild the Compound with remaining statements
  defp build_foreground_ast([single_statement]), do: single_statement

  defp build_foreground_ast(statements) do
    %__MODULE__{meta: nil, kind: :operand, statements: statements, redirects: []}
  end

  # Execute compound operand statements (cmd && cmd || cmd)
  # Implements short-circuit evaluation:
  # - && (and): execute next only if previous succeeded (exit_code == 0)
  # - || (or): execute next only if previous failed (exit_code != 0)
  # Every state update (variables, options, functions, aliases, traps, ...)
  # is passed to the next command and returned from the chain.
  # Output goes directly to sinks during execution
  defp execute_compound_operand([], _session_state, updates) do
    {:ok, %CommandResult{command: nil, exit_code: 0, error: nil}, updates}
  end

  defp execute_compound_operand([statement], session_state, updates) do
    updated_session = Script.apply_updates_to_session(session_state, updates)

    case Executor.execute(statement, updated_session, nil) do
      {:ok, result, stmt_updates} ->
        # Last command in &&/|| chain: use :ok for success, :error for failure
        # so the caller can distinguish from short-circuit (which always uses :ok)
        status = if (result.exit_code || 0) == 0, do: :ok, else: :error
        {status, result, Script.merge_state_updates(updates, stmt_updates)}

      {:ok, result} ->
        status = if (result.exit_code || 0) == 0, do: :ok, else: :error
        {status, result, updates}

      {:error, result} ->
        {:error, result}

      {:return, _result} = ret ->
        ret

      {:break, _result, _levels} = break ->
        break

      {:continue, _result, _levels} = continue ->
        continue

      {:exit, _result} = exit ->
        exit
    end
  end

  defp execute_compound_operand(
         [statement, {:operator, operator} | rest],
         session_state,
         updates
       ) do
    updated_session = Script.apply_updates_to_session(session_state, updates)
    # Suppress errexit for non-last commands in &&/|| chains (POSIX rule)
    suppressed_session = Helpers.suppress_errexit(updated_session)

    case Executor.execute(statement, suppressed_session, nil) do
      {:ok, result, stmt_updates} ->
        updates = Script.merge_state_updates(updates, stmt_updates)
        decide_continue(result.exit_code, operator, rest, session_state, updates, result)

      {:ok, result} ->
        decide_continue(result.exit_code, operator, rest, session_state, updates, result)

      {:error, result, stmt_updates} ->
        updates = Script.merge_state_updates(updates, stmt_updates)
        decide_continue(result.exit_code || 1, operator, rest, session_state, updates, result)

      {:error, result} ->
        decide_continue(result.exit_code || 1, operator, rest, session_state, updates, result)

      {:return, _result} = ret ->
        ret

      {:break, _result, _levels} = break ->
        break

      {:continue, _result, _levels} = continue ->
        continue

      {:exit, _result} = exit ->
        exit
    end
  end

  defp decide_continue(exit_code, operator, rest, session_state, updates, last_result) do
    cond do
      should_execute?(exit_code, operator) ->
        updates =
          Script.merge_state_updates(updates, %{special_vars_updates: %{"?" => exit_code}})

        execute_compound_operand(rest, session_state, updates)

      rest == [] ->
        {:ok, last_result, updates}

      true ->
        skip_and_continue(exit_code, rest, session_state, updates, last_result)
    end
  end

  defp should_execute?(exit_code, :and), do: exit_code == 0
  defp should_execute?(exit_code, :or), do: exit_code != 0

  defp skip_and_continue(exit_code, rest, session_state, updates, last_result) do
    case find_next_operator(rest) do
      {next_op, remaining} ->
        decide_continue(exit_code, next_op, remaining, session_state, updates, last_result)

      nil ->
        {:ok, last_result, updates}
    end
  end

  # Find the next operator in the statement list, skipping the command before it
  defp find_next_operator([]), do: nil
  defp find_next_operator([{:operator, op} | rest]), do: {op, rest}
  defp find_next_operator([_cmd]), do: nil
  defp find_next_operator([_cmd, {:operator, op} | rest]), do: {op, rest}
  defp find_next_operator([_cmd | rest]), do: find_next_operator(rest)

  defimpl String.Chars do
    # Filter separator tuples (used for formatting, not for simple string conversion)
    defp filter_separators(statements) do
      Enum.reject(statements, &match?({:separator, _}, &1))
    end

    # Compound with operators (&&, ||, &)
    def to_string(%{kind: :operand, statements: statements}) do
      statements
      |> filter_separators()
      |> Enum.map_join(" ", fn
        {:operator, :and} -> "&&"
        {:operator, :or} -> "||"
        {:operator, :bg} -> "&"
        node -> Kernel.to_string(node)
      end)
    end

    # Subshell: ( commands )
    def to_string(%{kind: :subshell, statements: statements}) do
      body_str =
        statements
        |> filter_separators()
        |> Enum.map_join("; ", &Kernel.to_string/1)

      "(#{body_str})"
    end

    # Command group: { commands; }
    def to_string(%{kind: :group, statements: statements}) do
      body_str =
        statements
        |> filter_separators()
        |> Enum.map_join("; ", &Kernel.to_string/1)

      "{ #{body_str}; }"
    end

    # Sequential (default)
    def to_string(%{statements: statements}) do
      statements
      |> filter_separators()
      |> Enum.map_join("; ", &Kernel.to_string/1)
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%{kind: kind, statements: statements, exit_code: exit_code}, opts) do
      stmt_count =
        Enum.count(statements, fn
          {:operator, _} -> false
          _ -> true
        end)

      kind_str = Atom.to_string(kind || :compound)

      base =
        concat([
          "#Compound{",
          color(kind_str, :atom, opts),
          ", ",
          color("#{stmt_count}", :number, opts),
          "}"
        ])

      if exit_code do
        concat([base, " => ", color("#{exit_code}", :number, opts)])
      else
        base
      end
    end
  end
end
