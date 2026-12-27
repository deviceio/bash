defmodule Bash.AST.ForLoop do
  @moduledoc """
  for NAME [in WORDS ... ] ; do COMMANDS; done

  Execute commands for each member in a list.

  The `for` loop executes a sequence of commands for each member in a list of items.  If `in WORDS ...;` is not present, then `in "$@"` is assumed. For each element in WORDS, NAME is set to that element, and the COMMANDS are executed.

  Exit Status:
  Returns the status of the last command executed.

  ## Examples

      # for var in one two three; do echo $var; done
      %ForLoop{
        variable: "var",
        items: [
          %Word{parts: [{:literal, "one"}]},
          %Word{parts: [{:literal, "two"}]},
          %Word{parts: [{:literal, "three"}]}
        ],
        body: [
          %Command{name: "echo", args: [%Word{parts: [{:variable, "var"}]}]}
        ]
      }

      # for file in *.txt; do process $file; done
      %ForLoop{
        variable: "file",
        items: [%Word{parts: [{:glob, "*.txt"}]}],
        body: [...]
      }
  """

  alias Bash.AST
  alias Bash.AST.Helpers
  alias Bash.Executor
  alias Bash.Script
  alias Bash.Statement
  alias Bash.Telemetry
  alias Bash.Variable

  @type t :: %__MODULE__{
          meta: AST.Meta.t(),
          variable: String.t() | nil,
          items: [AST.Word.t()],
          implicit: boolean(),
          body: [Statement.t()],
          # C-style for loop fields (optional)
          init: String.t() | nil,
          condition: String.t() | nil,
          update: String.t() | nil,
          # Execution results (nil before execution)
          exit_code: 0..255 | nil,
          state_updates: map(),
          iteration_count: non_neg_integer() | nil
        }

  defstruct [
    :meta,
    :variable,
    :items,
    :body,
    # C-style for loop (optional)
    init: nil,
    condition: nil,
    update: nil,
    implicit: false,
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

  # C-style for loop: for ((init; condition; update)); do body; done
  def execute(
        %__MODULE__{init: init, condition: condition, update: update, body: body} = ast,
        _stdin,
        session_state
      )
      when not is_nil(init) do
    started_at = DateTime.utc_now()

    {final_result, final_updates, iteration_count} =
      Telemetry.for_loop_span("c-style", 0, fn ->
        current_depth = Map.get(session_state, :loop_depth, 0)
        loop_session = Map.put(session_state, :loop_depth, current_depth + 1)

        executable_body = Helpers.executable_statements(body)

        {result, updates, iter_count} =
          execute_c_style_for(init, condition, update, executable_body, loop_session)

        exit_code = for_loop_exit_code(result)
        {{result, updates, iter_count}, %{iteration_count: iter_count, exit_code: exit_code}}
      end)

    completed_at = DateTime.utc_now()

    exit_code = for_loop_exit_code(final_result)

    executed_ast = %{
      ast
      | exit_code: exit_code,
        state_updates: final_updates,
        iteration_count: iteration_count,
        meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
    }

    case final_result do
      {:exit, result} ->
        {:exit, %{executed_ast | exit_code: result.exit_code}}

      {:break, result, levels} ->
        {:break, result, levels}

      {:continue, result, levels} ->
        {:continue, result, levels}

      _ ->
        {:ok, executed_ast, final_updates}
    end
  end

  # Traditional for loop: for var in items; do body; done
  def execute(
        %__MODULE__{variable: var_name, items: items, body: body, implicit: implicit} = ast,
        _stdin,
        session_state
      ) do
    started_at = DateTime.utc_now()

    # When implicit (no `in` keyword), iterate over positional parameters $@
    expanded_items =
      if implicit do
        expand_implicit_items(session_state)
      else
        expand_for_loop_items(items, session_state)
      end

    item_count = length(expanded_items)

    {final_result, final_updates, iteration_count} =
      Telemetry.for_loop_span(var_name, item_count, fn ->
        # Increment loop depth for break/continue validation
        current_depth = Map.get(session_state, :loop_depth, 0)
        loop_session = Map.put(session_state, :loop_depth, current_depth + 1)

        # Filter separators for execution (they're preserved in AST for formatting)
        executable_body = Helpers.executable_statements(body)

        # Execute the loop body for each item
        {result, updates, iter_count} =
          execute_for_loop(expanded_items, var_name, executable_body, loop_session, %{}, 0)

        exit_code = for_loop_exit_code(result)
        {{result, updates, iter_count}, %{iteration_count: iter_count, exit_code: exit_code}}
      end)

    completed_at = DateTime.utc_now()

    # Build the executed AST node with results
    exit_code = for_loop_exit_code(final_result)

    executed_ast = %{
      ast
      | exit_code: exit_code,
        state_updates: final_updates,
        iteration_count: iteration_count,
        meta: AST.Meta.mark_evaluated(ast.meta, started_at, completed_at)
    }

    case final_result do
      {:exit, result} ->
        {:exit, %{executed_ast | exit_code: result.exit_code}}

      {:return, result} ->
        {:return, result}

      {:break, result, levels} ->
        {:break, result, levels}

      {:continue, result, levels} ->
        {:continue, result, levels}

      _ ->
        {:ok, executed_ast, final_updates}
    end
  end

  defp for_loop_exit_code({:ok, %{exit_code: code}}) when is_integer(code), do: code
  defp for_loop_exit_code({:ok, nil}), do: 0
  defp for_loop_exit_code({:exit, _}), do: 0
  defp for_loop_exit_code({:return, _}), do: 0
  defp for_loop_exit_code(_), do: 1

  defp execute_for_loop(items, var_name, body, session_state, updates, count, last_exit \\ 0)

  defp execute_for_loop([], _var_name, _body, _session, updates, count, last_exit) do
    # No more items - loop completed normally with last body exit code
    {{:ok, %{exit_code: last_exit}}, updates, count}
  end

  defp execute_for_loop([item | rest], var_name, body, session_state, updates, count, _last_exit) do
    Executor.check_cancel(session_state)

    updates =
      Script.merge_state_updates(updates, %{variables: %{var_name => Variable.new(item)}})

    body_session = Script.apply_updates_to_session(session_state, updates)

    # Execute body and handle control flow
    case Helpers.execute_loop_body(body, body_session, %{}) do
      {:ok, result, body_updates} ->
        # Normal completion - continue to next iteration
        updates = Script.merge_state_updates(updates, body_updates)

        execute_for_loop(
          rest,
          var_name,
          body,
          session_state,
          updates,
          count + 1,
          result.exit_code || 0
        )

      {:continue, result, levels, body_updates} ->
        # Continue: skip rest of body, go to next iteration
        updates = Script.merge_state_updates(updates, body_updates)

        if levels > 1 do
          # Propagate continue to outer loop
          {{:continue, result, levels - 1}, updates, count + 1}
        else
          # Continue this loop
          execute_for_loop(
            rest,
            var_name,
            body,
            session_state,
            updates,
            count + 1,
            result.exit_code || 0
          )
        end

      {:break, result, levels, body_updates} ->
        # Break: exit this loop
        updates = Script.merge_state_updates(updates, body_updates)

        if levels > 1 do
          # Propagate break to outer loop
          {{:break, result, levels - 1}, updates, count + 1}
        else
          # Break out of this loop
          {{:ok, result}, updates, count + 1}
        end

      {:return, result} ->
        {{:return, result}, updates, count + 1}

      {:exit, result, body_updates} ->
        {{:exit, result}, Script.merge_state_updates(updates, body_updates), count + 1}

      {:error, result} ->
        # Error in body - continue but track error
        execute_for_loop(
          rest,
          var_name,
          body,
          session_state,
          updates,
          count + 1,
          result.exit_code || 1
        )
    end
  end

  defp expand_implicit_items(session_state) do
    case Map.get(session_state, :positional_params, []) do
      [current | _] -> current
      [] -> []
    end
  end

  defp expand_for_loop_items(items, session_state) do
    case Helpers.expand_word_list(items, session_state) do
      {words, _updates} ->
        words

      :brace_expansion_error ->
        Enum.flat_map(items, fn item ->
          item |> Helpers.word_to_string(session_state) |> String.split(~r/\s+/, trim: true)
        end)
    end
  end

  # C-style for loop execution
  alias Bash.Parser.Arithmetic, as: ArithParser
  alias Bash.AST.Arithmetic, as: Arith

  defp execute_c_style_for(init, condition, update, body, session_state) do
    # Execute init expression if not empty (e.g., "i=0")
    updates = eval_arith_updates(init, %{}, session_state)
    c_style_loop(condition, update, body, session_state, updates, 0)
  end

  defp c_style_loop(condition, update, body, session_state, updates, count) do
    iteration_session = Script.apply_updates_to_session(session_state, updates)

    # Evaluate condition (e.g., "i<3") - empty condition is always true
    arith_env = build_arith_env(iteration_session)
    cond_result = eval_arith_condition(condition, arith_env, iteration_session)

    if cond_result == 0 do
      # Condition is false - exit loop
      {{:ok, nil}, updates, count}
    else
      case Helpers.execute_loop_body(body, iteration_session, %{}) do
        {:ok, _result, body_updates} ->
          # Body completed - execute update (e.g., "i++") and continue
          updates = Script.merge_state_updates(updates, body_updates)
          updates = eval_arith_updates(update, updates, session_state)
          c_style_loop(condition, update, body, session_state, updates, count + 1)

        {:continue, _result, levels, body_updates} ->
          updates = Script.merge_state_updates(updates, body_updates)

          if levels > 1 do
            {{:continue, %{exit_code: 0}, levels - 1}, updates, count + 1}
          else
            # Continue this loop - execute update and go to next iteration
            updates = eval_arith_updates(update, updates, session_state)
            c_style_loop(condition, update, body, session_state, updates, count + 1)
          end

        {:break, result, levels, body_updates} ->
          updates = Script.merge_state_updates(updates, body_updates)

          if levels > 1 do
            {{:break, result, levels - 1}, updates, count + 1}
          else
            {{:ok, result}, updates, count + 1}
          end

        {:exit, result, body_updates} ->
          {{:exit, result}, Script.merge_state_updates(updates, body_updates), count + 1}

        {:return, result} ->
          {{:return, result}, updates, count + 1}

        {:error, _result} ->
          # Continue on error
          updates = eval_arith_updates(update, updates, session_state)
          c_style_loop(condition, update, body, session_state, updates, count + 1)
      end
    end
  end

  # Evaluate an arithmetic expression against the loop's state and add the
  # variables it assigned to the updates
  defp eval_arith_updates(expr, updates, session_state) do
    arith_session = Script.apply_updates_to_session(session_state, updates)
    arith_env = build_arith_env(arith_session)
    new_env = eval_arith_expr(expr, arith_env, arith_session)

    changed =
      for {name, value} <- new_env,
          value = arith_value(value),
          arith_value(Map.get(arith_env, name)) != value,
          into: %{},
          do: {name, Variable.new(value)}

    Script.merge_state_updates(updates, %{variables: changed})
  end

  # The arithmetic env can hold Variable structs and non-string values
  defp arith_value(%Variable{} = var), do: arith_value(Variable.get(var, nil))
  defp arith_value(value) when is_binary(value), do: value
  defp arith_value(value) when is_integer(value), do: Integer.to_string(value)
  defp arith_value(_value), do: ""

  defp build_arith_env(session_state) do
    # Get current variable values as strings for arithmetic evaluation
    Map.new(session_state.variables, fn {k, v} -> {k, Variable.get(v, nil) || "0"} end)
  end

  # Evaluate arithmetic expression, returning updated env
  # Empty or whitespace-only expressions return env unchanged
  defp eval_arith_expr(expr, env, session_state) when is_binary(expr) do
    trimmed = String.trim(expr)

    if trimmed == "" do
      env
    else
      # Pre-expand bash parameter expansions (e.g., ${#arr[@]}) before arithmetic parsing
      expanded =
        if session_state do
          pre_expand_arith_expr(trimmed, session_state, env)
        else
          trimmed
        end

      case ArithParser.parse(expanded) do
        {:ok, ast} ->
          case Arith.execute(ast, env) do
            {:ok, _result, new_env} -> new_env
            {:error, _} -> env
          end

        {:error, _} ->
          env
      end
    end
  end

  defp eval_arith_expr(nil, env, _session_state), do: env

  # Evaluate arithmetic condition, returning 0 (false) or 1 (true)
  # Empty condition is always true (1) in bash
  defp eval_arith_condition(cond_expr, env, session_state) when is_binary(cond_expr) do
    trimmed = String.trim(cond_expr)

    if trimmed == "" do
      1
    else
      expanded =
        if session_state do
          pre_expand_arith_expr(trimmed, session_state, env)
        else
          trimmed
        end

      case ArithParser.parse(expanded) do
        {:ok, ast} ->
          case Arith.execute(ast, env) do
            {:ok, result, _new_env} -> result
            {:error, _} -> 0
          end

        {:error, _} ->
          0
      end
    end
  end

  defp eval_arith_condition(nil, _env, _session_state), do: 1

  defp pre_expand_arith_expr(expr, session_state, arith_env) do
    # Use session variables for complex expansions like ${#arr[@]},
    # but overlay scalar arith_env values only for non-array variables
    env_as_vars = Map.new(arith_env, fn {k, v} -> {k, Variable.new(to_string(v))} end)

    variables =
      Enum.reduce(env_as_vars, session_state.variables, fn {k, v}, acc ->
        case Map.get(acc, k) do
          %Variable{attributes: %{array_type: type}} when type in [:indexed, :associative] ->
            acc

          _ ->
            Map.put(acc, k, v)
        end
      end)

    # Expand ${#name[@]} and ${#name[*]} (array length) patterns
    expr =
      Regex.replace(~r/\$\{#(\w+)\[@\]\}|\$\{#(\w+)\[\*\]\}/, expr, fn _, n1, n2 ->
        name = if n1 != "", do: n1, else: n2

        case Map.get(variables, name) do
          %Variable{} = var -> Integer.to_string(Variable.length(var))
          _ -> "0"
        end
      end)

    # Expand ${#name} (string length)
    expr =
      Regex.replace(~r/\$\{#(\w+)\}/, expr, fn _, name ->
        case Map.get(variables, name) do
          %Variable{} = var -> Integer.to_string(Variable.length(var))
          _ -> "0"
        end
      end)

    # Expand ${name} simple variable references
    Regex.replace(~r/\$\{(\w+)\}/, expr, fn _, name ->
      case Map.get(variables, name) do
        %Variable{} = var -> Variable.get(var, nil) || "0"
        _ -> "0"
      end
    end)
  end

  alias Bash.AST.Formatter

  # Convert to Bash string with formatting context.
  @doc false
  def to_bash(%__MODULE__{variable: variable, items: items, body: body}, %Formatter{} = fmt) do
    indent = Formatter.current_indent(fmt)
    inner_fmt = Formatter.indent(fmt)
    items_str = Enum.map_join(items, " ", &Kernel.to_string/1)
    body_str = Formatter.serialize_body(body, inner_fmt)
    "for #{variable} in #{items_str}; do\n#{body_str}\n#{indent}done"
  end

  defimpl String.Chars do
    alias Bash.AST.Formatter

    def to_string(%Bash.AST.ForLoop{} = for_loop) do
      Bash.AST.ForLoop.to_bash(for_loop, Formatter.new())
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%{variable: variable, items: items, exit_code: exit_code}, opts) do
      item_count = length(items)

      base =
        concat([
          "#For{",
          color(variable, :atom, opts),
          ", ",
          color("#{item_count}", :number, opts),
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
