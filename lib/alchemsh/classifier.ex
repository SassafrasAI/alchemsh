defmodule Alchemsh.Classifier do
  @moduledoc """
  Decide whether a line is Elixir or a shell command.

  This is the same idea as xonsh. A line that is valid Elixir stays Elixir
  when its names are real Elixir names. A line whose first word is a program,
  a builtin, or an alias, or that uses pipes and redirects, runs as a shell
  command. `$(...)` and `$NAME` inside Elixir are rewritten before evaluation.
  """

  @binary_ops [:>, :<, :/, :-, :+, :*, :==, :!=, :<=, :>=, :=~, :--, :++, :<>, :|]

  def classify(line, ctx) when is_binary(line) do
    case String.trim(line) do
      "" -> :empty
      "#" <> _ -> :empty
      _ -> classify_line(line, ctx)
    end
  end

  defp classify_line(line, ctx) do
    cond do
      elixir_syntax?(line) and not shell_only_syntax?(line) ->
        classify_elixir_block(line)

      shell_forced?(line, ctx) ->
        finish_shell(line)

      true ->
        case quoted(line) do
          {:ok, ast} ->
            if prefer_shell?(ast, line, ctx), do: finish_shell(line), else: :elixir

          {:error, err} ->
            classify_error(line, err, ctx)
        end
    end
  end

  defp classify_elixir_block(line) do
    case quoted(line) do
      {:ok, _} ->
        :elixir

      {:error, err} ->
        if incomplete?(err) or match?({:incomplete, _}, Alchemsh.Text.balance(line)) do
          {:continue, :elixir}
        else
          # `echo hi |> String.trim` does not parse, but the left side is a command.
          if shell_forced?(line, empty_ctx()) do
            finish_shell(line)
          else
            {:error, format_error(err)}
          end
        end
    end
  end

  defp finish_shell(line) do
    case Alchemsh.Text.balance(line) do
      :closed -> :shell
      {:incomplete, _} -> {:continue, :shell}
    end
  end

  defp classify_error(line, err, ctx) do
    name = Alchemsh.Text.command_name(line)

    cond do
      match?({:incomplete, _}, Alchemsh.Text.balance(line)) and commandish?(name, ctx) ->
        {:continue, :shell}

      incomplete?(err) and not commandish?(name, ctx) ->
        {:continue, :elixir}

      commandish?(name, ctx) or shell_only_syntax?(line) ->
        finish_shell(line)

      auto_cd_path?(line, ctx) ->
        finish_shell(line)

      splice?(line) and preprocessed_ok?(line) ->
        :elixir

      incomplete?(err) ->
        {:continue, :elixir}

      true ->
        {:error, format_error(err)}
    end
  end

  defp prefer_shell?(ast, line, ctx) do
    cond do
      explicit_call?(line) -> false
      elixir_syntax?(line) -> false
      proper_special?(ast) -> false
      auto_cd_path?(line, ctx) and not bound_var?(ast, ctx) -> true
      true -> shell_ast?(ast, line, ctx)
    end
  end

  defp shell_forced?(line, ctx) do
    name = Alchemsh.Text.command_name(line)

    cond do
      shell_only_syntax?(line) -> true
      explicit_call?(line) -> false
      elixir_syntax?(line) -> false
      leading_assign?(line) -> true
      semicolon_shell?(line, ctx) -> true
      bare_boolean?(name, line) -> false
      builtin_word?(name) -> true
      commandish?(name, ctx) and flaggy?(line) -> true
      true -> false
    end
  end

  defp semicolon_shell?(line, ctx) do
    case Alchemsh.Text.split_and_or(line) do
      {:ok, [{_, first} | [_ | _]]} ->
        name = Alchemsh.Text.command_name(first)
        not explicit_call?(first) and (builtin_word?(name) or commandish?(name, ctx))

      _ ->
        false
    end
  end

  # `true` and `false` are Elixir atoms. They stay Elixir unless the line is
  # clearly a command (`true --help`, `false && echo hi`).
  defp bare_boolean?(name, line) when name in ["true", "false"] do
    String.trim(line) == name
  end

  defp bare_boolean?(_, _), do: false

  defp shell_ast?(ast, line, ctx) do
    case shape(ast) do
      {:call, name, arity, meta} ->
        cond do
          builtin_word?(Atom.to_string(name)) ->
            true

          Alchemsh.Context.imported?(ctx, name, arity) and not flag_meta?(meta, line) ->
            false

          commandish?(Atom.to_string(name), ctx) ->
            true

          true ->
            false
        end

      {:var, name} ->
        word = Atom.to_string(name)

        cond do
          Alchemsh.Context.bound?(ctx, name) -> false
          word in ["true", "false"] -> false
          builtin_word?(word) or commandish?(word, ctx) -> true
          ctx.config.auto_cd and Alchemsh.Which.directory?(word, ctx) -> true
          true -> false
        end

      {:op, name} ->
        word = Atom.to_string(name)

        not Alchemsh.Context.bound?(ctx, name) and
          (commandish?(word, ctx) or builtin_word?(word))

      _ ->
        false
    end
  end

  # Operator clause MUST precede the generic `{name, meta, args}` clause.
  defp shape({op, _meta, [left, _right]}) when op in @binary_ops do
    case leftmost(left) do
      name when is_atom(name) -> {:op, name}
      _ -> :other
    end
  end

  defp shape({name, meta, args}) when is_atom(name) and is_list(args) do
    {:call, name, length(args), meta}
  end

  defp shape({name, _meta, ctx}) when is_atom(name) and (is_atom(ctx) or is_nil(ctx)) do
    {:var, name}
  end

  defp shape(_), do: :other

  defp bound_var?({name, _meta, ctx_atom}, ctx)
       when is_atom(name) and (is_atom(ctx_atom) or is_nil(ctx_atom)) do
    Alchemsh.Context.bound?(ctx, name)
  end

  defp bound_var?(_, _), do: false

  defp leftmost({op, _, [left, _]}) when op in @binary_ops, do: leftmost(left)
  defp leftmost({name, _, ctx}) when is_atom(name) and (is_atom(ctx) or is_nil(ctx)), do: name
  defp leftmost({name, _, args}) when is_atom(name) and is_list(args), do: name
  defp leftmost({_op, _, [arg]}), do: leftmost(arg)
  defp leftmost(_), do: nil

  defp proper_special?({:alias, _, [{:__aliases__, _, _} | _]}), do: true
  defp proper_special?({:import, _, [{:__aliases__, _, _} | _]}), do: true
  defp proper_special?({:require, _, [{:__aliases__, _, _} | _]}), do: true
  defp proper_special?({:use, _, [{:__aliases__, _, _} | _]}), do: true
  defp proper_special?(_), do: false

  defp explicit_call?(line) do
    String.match?(String.trim_leading(line), ~r/^[a-z_][\w]*\s*\(/)
  end

  defp elixir_syntax?(line) do
    unquoted = Alchemsh.Text.strip_quoted(line)
    trimmed = String.trim_leading(unquoted)

    String.contains?(unquoted, "|>") or
      String.starts_with?(trimmed, [
        "def ",
        "defp ",
        "defmodule ",
        "fn ",
        "fn(",
        "case ",
        "cond ",
        "if ",
        "unless ",
        "with ",
        "for ",
        "quote ",
        "receive ",
        "try "
      ]) or
      String.contains?(unquoted, ["%{", "do:", " do\n", " do\r", "\ndo", " end"])
  end

  defp shell_only_syntax?(line) do
    if Alchemsh.Text.has_heredoc?(line) do
      true
    else
      case Alchemsh.Text.split_pipes(line) do
        {:ok, segs} when length(segs) > 1 ->
          true

        _ ->
          case Alchemsh.Text.split_logical(line) do
            {:ok, segs} when length(segs) > 1 -> true
            _ -> false
          end
      end
    end
  end

  defp leading_assign?(line) do
    String.match?(String.trim_leading(line), ~r/^[A-Za-z_][A-Za-z0-9_]*=\S/)
  end

  defp flaggy?(line) do
    String.match?(String.trim_leading(line), ~r/^\S+\s+--?\w/)
  end

  defp flag_meta?(meta, line) when is_list(meta) do
    Keyword.has_key?(meta, :ambiguous_op) or flaggy?(line)
  end

  defp flag_meta?(_, line), do: flaggy?(line)

  defp builtin_word?(name) when is_binary(name), do: Alchemsh.Which.builtin?(name)
  defp builtin_word?(_), do: false

  defp auto_cd_path?(line, ctx) do
    path = String.trim(line)

    ctx.config.auto_cd and path != "" and
      not String.contains?(path, [" ", "\t", "\n", "|", ">", "<", "&", ";"]) and
      Alchemsh.Which.directory?(path, ctx)
  end

  defp commandish?(nil, _ctx), do: false

  defp commandish?(name, ctx) when is_binary(name) do
    Alchemsh.Which.builtin?(name) or
      Map.has_key?(ctx.aliases, name) or
      Alchemsh.Which.find(name, ctx) != nil
  end

  defp splice?(line), do: String.contains?(line, "$") or String.contains?(line, "`")

  defp preprocessed_ok?(line) do
    match?({:ok, _}, quoted(Alchemsh.Preprocessor.expand(line)))
  end

  defp quoted(line) do
    {result, _diagnostics} = Code.with_diagnostics(fn -> Code.string_to_quoted(line) end)
    result
  end

  defp incomplete?({_meta, message, token}) do
    message = IO.iodata_to_binary(message)

    token == "" or String.contains?(message, "missing terminator") or
      String.contains?(message, "unexpected end of expression")
  end

  defp incomplete?(_), do: false

  defp format_error({_meta, message, token}) do
    IO.iodata_to_binary(message) <>
      if(token in [nil, ""], do: "", else: ": " <> IO.iodata_to_binary(token))
  end

  defp empty_ctx do
    %Alchemsh.Context{
      cwd: "/",
      env: %{"PATH" => []},
      config: %{auto_cd: false},
      lexical_env: :elixir.env_for_eval([])
    }
  end
end
