defmodule Alchemsh.Builtins do
  @moduledoc false

  alias Alchemsh.Context
  alias Alchemsh.Result
  alias Alchemsh.Which

  def names, do: Which.builtins()

  def dispatch(name, args, ctx, opts \\ [])

  def dispatch("cd", args, ctx, _opts), do: cd(args, ctx)
  def dispatch("pwd", _args, ctx, _opts), do: ok((ctx.cwd || "") <> "\n", ctx)
  def dispatch("pushd", args, ctx, _opts), do: pushd(args, ctx)
  def dispatch("popd", _args, ctx, _opts), do: popd(ctx)
  def dispatch("dirs", _args, ctx, _opts), do: dirs(ctx)
  def dispatch("z", args, ctx, _opts), do: z_jump(args, ctx)
  def dispatch("export", args, ctx, _opts), do: export(args, ctx)
  def dispatch("unset", args, ctx, _opts), do: unset(args, ctx)
  def dispatch("alias", args, ctx, _opts), do: alias_cmd(args, ctx)
  def dispatch("unalias", args, ctx, _opts), do: unalias(args, ctx)
  def dispatch("abbr", args, ctx, _opts), do: abbr_cmd(args, ctx)
  def dispatch("unabbr", args, ctx, _opts), do: unabbr_cmd(args, ctx)
  def dispatch("bind", args, ctx, _opts), do: bind_cmd(args, ctx)
  def dispatch("unbind", args, ctx, _opts), do: unbind_cmd(args, ctx)
  def dispatch("source-sh", args, ctx, _opts), do: source_sh_cmd(args, ctx)
  def dispatch("trust", args, ctx, _opts), do: trust_cmd(args, ctx)
  def dispatch("allow", args, ctx, _opts), do: trust_cmd(args, ctx)
  def dispatch("untrust", args, ctx, _opts), do: untrust_cmd(args, ctx)
  def dispatch("deny", args, ctx, _opts), do: untrust_cmd(args, ctx)
  def dispatch("history", args, ctx, _opts), do: history(args, ctx)
  def dispatch("jobs", _args, ctx, _opts), do: jobs(ctx)
  def dispatch("fg", args, ctx, _opts), do: fg(args, ctx)
  def dispatch("bg", args, ctx, _opts), do: bg(args, ctx)
  def dispatch("disown", args, ctx, _opts), do: disown(args, ctx)
  def dispatch("exit", args, ctx, _opts), do: quit(args, ctx)
  def dispatch("quit", args, ctx, _opts), do: quit(args, ctx)
  def dispatch("which", args, ctx, _opts), do: which(args, ctx)
  def dispatch("type", args, ctx, _opts), do: type_cmd(args, ctx)
  def dispatch("source", args, ctx, _opts), do: source(args, ctx)
  def dispatch("help", _args, ctx, _opts), do: ok(help_text(), ctx)
  def dispatch("set", args, ctx, _opts), do: set_cmd(args, ctx)
  def dispatch("command", args, ctx, opts), do: command(args, ctx, opts)
  def dispatch("true", _args, ctx, _opts), do: {:ok, %Result{status: 0}, ctx}
  def dispatch("false", _args, ctx, _opts), do: {:ok, %Result{status: 1}, ctx}
  def dispatch(name, _args, ctx, _opts), do: {:error, "unknown builtin: #{name}", ctx}

  defp cd([], ctx), do: cd([Which.home(ctx)], ctx)
  defp cd(["-"], ctx), do: cd([ctx.oldpwd || ctx.cwd], ctx)

  defp cd([_one, _two | _], ctx) do
    {:ok, %Result{status: 1, out: "cd: too many arguments\n"}, ctx}
  end

  defp cd([path], ctx) do
    target = Which.expand_path(path, ctx)

    case File.cd(target) do
      :ok ->
        old = ctx.cwd || target
        ctx = %{ctx | cwd: target, oldpwd: old}
        ctx = ctx |> Context.put_env("PWD", target) |> Context.put_env("OLDPWD", old)
        ctx = run_chdir_hooks(ctx, old)
        ctx = if Map.get(ctx.config, :auto_venv, false), do: Alchemsh.Foreign.venv_chdir_hook(ctx, old), else: ctx
        ctx = Alchemsh.AutoEnv.sync(ctx)
        {:ok, %Result{status: 0, out: ""}, ctx}

      {:error, reason} ->
        {:ok, %Result{status: 1, out: "cd: #{path}: #{:file.format_error(reason)}\n"}, ctx}
    end
  end

  defp run_chdir_hooks(ctx, old) do
    funs = Map.get(ctx.hooks || %{}, :chdir, [])

    Enum.reduce(funs, ctx, fn fun, acc ->
      try do
        case fun.(acc, old) do
          %Context{} = next -> next
          _ -> acc
        end
      rescue
        _ -> acc
      end
    end)
  end

  defp export([], ctx) do
    out =
      ctx.env
      |> Enum.sort()
      |> Enum.map_join("\n", fn {key, value} ->
        "export #{key}=#{Context.export_string(key, value)}"
      end)

    ok(if(out == "", do: "", else: out <> "\n"), ctx)
  end

  defp export(args, ctx) do
    ctx =
      Enum.reduce(args, ctx, fn arg, ctx ->
        case String.split(arg, "=", parts: 2) do
          [name, value] when name != "" -> Context.put_env(ctx, name, value)
          [name] when name != "" -> Context.put_env(ctx, name, Context.get_env(ctx, name) || "")
          _ -> ctx
        end
      end)

    {:ok, %Result{}, ctx}
  end

  defp unset(args, ctx) do
    ctx = Enum.reduce(args, ctx, &Context.delete_env(&2, &1))
    {:ok, %Result{}, ctx}
  end

  defp alias_cmd([], ctx) do
    out =
      ctx.aliases
      |> Enum.sort()
      |> Enum.map_join("\n", fn {name, value} -> format_alias(name, value) end)

    ok(newline(out), ctx)
  end

  defp alias_cmd([name], ctx) do
    case Map.fetch(ctx.aliases, name) do
      {:ok, value} -> ok(format_alias(name, value) <> "\n", ctx)
      :error -> {:ok, %Result{status: 1, out: "alias: #{name}: not found\n"}, ctx}
    end
  end

  defp alias_cmd([name | rest], ctx) do
    ctx = %{ctx | aliases: Map.put(ctx.aliases, name, {:cmd, Enum.join(rest, " ")})}
    {:ok, %Result{}, ctx}
  end

  defp unalias(args, ctx) do
    ctx = %{ctx | aliases: Map.drop(ctx.aliases, args)}
    {:ok, %Result{}, ctx}
  end

  defp pushd([], ctx) do
    case ctx.dir_stack do
      [top | rest] ->
        prev = ctx.cwd
        case cd([top], ctx) do
          {:ok, %Result{status: 0}, ctx} ->
            ctx = %{ctx | dir_stack: [prev | rest]}
            dirs(ctx)

          other ->
            other
        end

      [] ->
        {:ok, %Result{status: 1, out: "pushd: no other directory\n"}, ctx}
    end
  end

  defp pushd([dir | _], ctx) do
    prev = ctx.cwd

    case cd([dir], ctx) do
      {:ok, %Result{status: 0}, ctx} ->
        ctx = %{ctx | dir_stack: [prev | ctx.dir_stack]}
        dirs(ctx)

      other ->
        other
    end
  end

  defp popd(ctx) do
    case ctx.dir_stack do
      [] ->
        {:ok, %Result{status: 1, out: "popd: directory stack empty\n"}, ctx}

      [top | rest] ->
        case cd([top], ctx) do
          {:ok, %Result{status: 0}, ctx} ->
            ctx = %{ctx | dir_stack: rest}
            dirs(ctx)

          other ->
            other
        end
    end
  end

  defp dirs(ctx) do
    entries = [ctx.cwd | ctx.dir_stack] |> Enum.join(" ")
    ok(entries <> "\n", ctx)
  end

  defp abbr_cmd([], ctx) do
    out =
      ctx.abbrevs
      |> Enum.sort()
      |> Enum.map_join("\n", fn {name, val} -> "abbr #{name} #{val}" end)

    ok(newline(out), ctx)
  end

  defp abbr_cmd([name], ctx) do
    case Map.fetch(ctx.abbrevs, name) do
      {:ok, val} -> ok("abbr #{name} #{val}\n", ctx)
      :error -> {:ok, %Result{status: 1, out: "abbr: #{name}: not found\n"}, ctx}
    end
  end

  defp abbr_cmd([name | rest], ctx) do
    ctx = %{ctx | abbrevs: Map.put(ctx.abbrevs, name, Enum.join(rest, " "))}
    {:ok, %Result{}, ctx}
  end

  defp unabbr_cmd(args, ctx) do
    ctx = %{ctx | abbrevs: Map.drop(ctx.abbrevs, args)}
    {:ok, %Result{}, ctx}
  end

  defp trust_cmd(["--list"], ctx) do
    dirs = Alchemsh.AutoEnv.list_trusted(ctx)
    out = if dirs == [], do: "", else: Enum.join(dirs, "\n") <> "\n"
    ok(out, ctx)
  end

  defp trust_cmd([], ctx), do: do_trust(ctx.cwd || File.cwd!(), ctx)
  defp trust_cmd([dir | _], ctx), do: do_trust(dir, ctx)

  defp do_trust(dir, ctx) do
    case Alchemsh.AutoEnv.trust(dir, ctx) do
      {:ok, msg, ctx} -> ok(msg <> "\n", ctx)
      {:error, msg, ctx} -> {:ok, %Result{status: 1, out: msg <> "\n"}, ctx}
    end
  end

  defp untrust_cmd([], ctx), do: do_untrust(ctx.cwd || File.cwd!(), ctx)
  defp untrust_cmd([dir | _], ctx), do: do_untrust(dir, ctx)

  defp do_untrust(dir, ctx) do
    {:ok, msg, ctx} = Alchemsh.AutoEnv.untrust(dir, ctx)
    ok(msg <> "\n", ctx)
  end

  defp z_jump([], ctx) do
    dirs = Alchemsh.History.top_dirs(ctx, "")

    if dirs == [] do
      {:ok, %Result{status: 1, out: "z: no directory history yet\n"}, ctx}
    else
      ok(Enum.join(Enum.take(dirs, 15), "\n") <> "\n", ctx)
    end
  end

  defp z_jump(args, ctx) do
    query = Enum.join(args, " ")

    case Alchemsh.History.top_dirs(ctx, query) do
      [best | _] -> cd([best], ctx)
      [] -> {:ok, %Result{status: 1, out: "z: no matching directory for #{query}\n"}, ctx}
    end
  end

  defp history(args, ctx) do
    {flags, rest} = Enum.split_with(args, &String.starts_with?(&1, "-"))
    cwd_only = "--cwd" in flags
    failed_only = "--failed" in flags
    query = Enum.join(rest, " ")

    entries =
      if ctx.history_meta != [] do
        ctx.history_meta
      else
        Enum.map(ctx.history, &%{"cmd" => &1, "cwd" => "", "status" => 0})
      end

    out =
      entries
      |> Enum.with_index(1)
      |> Enum.filter(fn {entry, _idx} ->
        (not cwd_only or entry["cwd"] == ctx.cwd) and
          (not failed_only or (entry["status"] || 0) != 0) and
          (query == "" or String.contains?(entry["cmd"] || "", query))
      end)
      |> Enum.map_join("\n", fn {entry, index} ->
        "#{String.pad_leading(Integer.to_string(index), 4)}  #{entry["cmd"]}"
      end)

    ok(newline(out), ctx)
  end

  defp jobs(ctx) do
    out =
      Enum.map_join(ctx.jobs, "", fn job ->
        "[#{job.id}]  #{job.state}  #{job.command}\n"
      end)

    ok(out, ctx)
  end

  defp fg(args, ctx), do: job_control(args, ctx, :foreground)
  defp bg(args, ctx), do: job_control(args, ctx, :background)

  defp job_control(args, ctx, mode) do
    case find_job(args, ctx) do
      nil ->
        {:ok, %Result{status: 1, out: "no current job\n"}, ctx}

      %{state: state} = job when state in [:stopped, :running] and mode == :foreground ->
        Alchemsh.Proc.adopt(job, ctx, :foreground)

      %{state: :stopped} = job when mode == :background ->
        Alchemsh.Proc.adopt(job, ctx, :background)

      job when mode == :background ->
        {:ok, %Result{status: 0, out: "[#{job.id}] #{job.state}\n"}, ctx}

      _job ->
        {:ok, %Result{status: 1, out: "job is not stopped\n"}, ctx}
    end
  end

  defp disown(args, ctx) do
    case find_job(args, ctx) do
      nil -> {:ok, %Result{status: 1, out: "no current job\n"}, ctx}
      job -> {:ok, %Result{}, %{ctx | jobs: Enum.reject(ctx.jobs, &(&1.id == job.id))}}
    end
  end

  defp find_job([], ctx) do
    ctx.jobs |> Enum.reject(&(&1.state == :done)) |> List.last()
  end

  defp find_job([spec | _], ctx) do
    id =
      case Integer.parse(String.trim_leading(spec, "%")) do
        {number, ""} -> number
        _ -> nil
      end

    Enum.find(ctx.jobs, &(&1.id == id and &1.state != :done))
  end

  defp quit([], ctx), do: {:exit, ctx.last_status || 0, ctx}

  defp quit([code | _], ctx) do
    case Integer.parse(code) do
      {number, ""} -> {:exit, number, ctx}
      _ -> {:ok, %Result{status: 2, out: "exit: numeric argument required\n"}, ctx}
    end
  end

  defp which([], ctx), do: {:ok, %Result{status: 1, out: "which: missing name\n"}, ctx}

  defp which([name | _], ctx) do
    cond do
      Which.builtin?(name) ->
        ok("#{name}: shell builtin\n", ctx)

      Map.has_key?(ctx.aliases, name) ->
        ok("#{name}: aliased to #{alias_target(ctx.aliases[name])}\n", ctx)

      path = Which.find(name, ctx) ->
        ok(path <> "\n", ctx)

      true ->
        {:ok, %Result{status: 1, out: "which: #{name}: not found\n"}, ctx}
    end
  end

  defp type_cmd([], ctx), do: which([], ctx)
  defp type_cmd(args, ctx), do: which(args, ctx)

  defp source([], ctx), do: {:ok, %Result{status: 1, out: "source: missing file\n"}, ctx}

  defp source([file | _], ctx) do
    path = Which.expand_path(file, ctx)

    case File.read(path) do
      {:ok, body} ->
        case Alchemsh.Engine.run_source(body, ctx, record: false) do
          {:ok, _last, ctx} -> {:ok, %Result{status: ctx.last_status}, ctx}
          {:error, message, ctx} -> {:error, message, ctx}
          {:exit, code, ctx} -> {:exit, code, ctx}
        end

      {:error, reason} ->
        {:ok, %Result{status: 1, out: "source: #{file}: #{:file.format_error(reason)}\n"}, ctx}
    end
  end

  defp set_cmd([], ctx) do
    lines = [
      "auto_cd #{on_off(ctx.config.auto_cd)}",
      "starship #{format_starship(Map.get(ctx.config, :starship, :auto))}",
      "vi_mode #{on_off(Map.get(ctx.config, :vi_mode, false))}",
      "highlight #{on_off(Map.get(ctx.config, :highlight, true))}",
      "autosuggest #{on_off(Map.get(ctx.config, :autosuggest, true))}",
      "shell_integration #{on_off(Map.get(ctx.config, :shell_integration, true))}",
      "transient_prompt #{on_off(Map.get(ctx.config, :transient_prompt, false))}",
      "rprompt #{on_off(Map.get(ctx.config, :rprompt, true))}",
      "external_completer #{format_ext_completer(Map.get(ctx.config, :external_completer, :auto))}",
      "auto_venv #{on_off(Map.get(ctx.config, :auto_venv, false))}"
    ]

    ok(Enum.join(lines, "\n") <> "\n", ctx)
  end

  defp set_cmd(["starship", "auto"], ctx) do
    {:ok, %Result{}, %{ctx | config: Map.put(ctx.config, :starship, :auto)}}
  end

  defp set_cmd(["starship", flag], ctx) when flag in ~w(on off true false) do
    enabled = flag in ~w(on true)
    {:ok, %Result{}, %{ctx | config: Map.put(ctx.config, :starship, enabled)}}
  end

  defp set_cmd(["external_completer", mode], ctx) when mode in ~w(auto carapace fish off false) do
    val =
      case mode do
        "auto" -> :auto
        "carapace" -> :carapace
        "fish" -> :fish
        _ -> false
      end

    {:ok, %Result{}, %{ctx | config: Map.put(ctx.config, :external_completer, val)}}
  end

  defp set_cmd([key, flag], ctx)
       when key in ~w(auto_cd vi_mode highlight autosuggest git_dirty shell_integration transient_prompt rprompt auto_venv) and
              flag in ~w(on off true false) do
    enabled = flag in ~w(on true)
    {:ok, %Result{}, %{ctx | config: Map.put(ctx.config, String.to_atom(key), enabled)}}
  end

  defp set_cmd(_args, ctx) do
    {:ok,
     %Result{
       status: 1,
       out:
         "set: usage: set auto_cd|starship|vi_mode|highlight|autosuggest|shell_integration|transient_prompt|rprompt|external_completer|auto_venv on|off|auto\n"
     }, ctx}
  end

  defp bind_cmd([], ctx) do
    out =
      (ctx.keybindings || %{})
      |> Enum.sort()
      |> Enum.map_join("\n", fn {k, v} -> "bind #{k} #{format_binding(v)}" end)

    ok(newline(out), ctx)
  end

  defp bind_cmd([spec], ctx) do
    norm = Alchemsh.Keys.normalize_spec(spec)

    case Map.fetch(ctx.keybindings || %{}, norm) do
      {:ok, val} -> ok("bind #{norm} #{format_binding(val)}\n", ctx)
      :error -> {:ok, %Result{status: 1, out: "bind: #{norm}: not bound\n"}, ctx}
    end
  end

  defp bind_cmd([spec | rest], ctx) do
    norm = Alchemsh.Keys.normalize_spec(spec)
    cmd = Enum.join(rest, " ")
    {:ok, %Result{}, %{ctx | keybindings: Map.put(ctx.keybindings || %{}, norm, cmd)}}
  end

  defp unbind_cmd([], ctx) do
    {:ok, %Result{status: 1, out: "unbind: missing key spec\n"}, ctx}
  end

  defp unbind_cmd(args, ctx) do
    keys = Enum.map(args, &Alchemsh.Keys.normalize_spec/1)
    {:ok, %Result{}, %{ctx | keybindings: Map.drop(ctx.keybindings || %{}, keys)}}
  end

  defp source_sh_cmd([], ctx) do
    {:ok, %Result{status: 1, out: "source-sh: missing file\n"}, ctx}
  end

  defp source_sh_cmd([file | args], ctx) do
    case Alchemsh.Foreign.source_sh(file, args: args, ctx: ctx, apply: true) do
      {:ok, %{ctx: next_ctx}} -> {:ok, %Result{status: 0, out: ""}, next_ctx}
      {:error, msg} -> {:ok, %Result{status: 1, out: "source-sh: #{msg}\n"}, ctx}
    end
  end

  defp format_binding(v) when is_binary(v), do: v
  defp format_binding(v) when is_atom(v), do: ":#{v}"
  defp format_binding(v) when is_function(v), do: "<function>"
  defp format_binding(v), do: inspect(v)

  defp format_ext_completer(:auto), do: "auto"
  defp format_ext_completer(:carapace), do: "carapace"
  defp format_ext_completer(:fish), do: "fish"
  defp format_ext_completer(_), do: "off"

  defp on_off(true), do: "on"
  defp on_off(_), do: "off"

  defp format_starship(:auto), do: "auto"
  defp format_starship(true), do: "on"
  defp format_starship(_), do: "off"

  defp command([], ctx, _opts) do
    {:ok, %Result{status: 1, out: "command: usage: command name [args]\n"}, ctx}
  end

  defp command([name | args], ctx, opts) do
    words = Enum.map([name | args], &lit/1)
    redirects = Keyword.get(opts, :redirects, [])
    cmd = %Alchemsh.Parser.Command{words: words, redirects: redirects}
    Alchemsh.Executor.run_command(cmd, ctx, Keyword.put(opts, :aliases, false), nil)
  end

  defp lit(text), do: %Alchemsh.Parser.Word{parts: [{:lit, text}]}

  defp format_alias(name, {:cmd, text}), do: "alias #{name} #{text}"
  defp format_alias(name, {:fun, _}), do: "alias #{name} <function>"
  defp format_alias(name, other), do: "alias #{name} #{inspect(other)}"

  defp alias_target({:cmd, text}), do: text
  defp alias_target({:fun, _}), do: "<function>"
  defp alias_target(other), do: inspect(other)

  defp ok(out, ctx), do: {:ok, %Result{status: 0, out: out}, ctx}
  defp newline(""), do: ""
  defp newline(text), do: text <> "\n"

  defp help_text do
    """
    alchemsh builtins:
      cd pwd pushd popd dirs z export unset alias unalias abbr unabbr
      bind unbind source-sh trust untrust allow deny
      jobs fg bg disown exit quit
      which type source history help set command
      true false

    Elixir runs as Elixir. Programs, pipes, and redirects run as a shell.
    $(cmd) and ~o(cmd) capture stdout. $[cmd] and ~x(cmd) run in the foreground.
    Helpers: lines/1, from_json/1, to_json/1, from_toml/1, to_toml/1, to_csv/1,
             open/1, save/2, clip/1, paste/0, source_sh/1, env_from/1,
             activate_venv/0, deactivate_venv/0, table/1, show/1, glob/1, stat/0, stat/1,
             cols/1, where/2, where/3, pick/2, pluck/2, top/2, top/3, bottom/2, bottom/3, tally/1, tally/2,
             v/0, last_result/0, ssh_run/2, ssh_stream/2, ssh_map/2, supervise/2, logs/1, services/0,
             on_change/2, attach/1, rpc/4, node_info/0, pmap/2, retry/2,
             memo/2, stash/2, fetch/1, reload/0, hexdump/1, jsonl/1, csv/1, kv/1, regex_table/2.
    """
  end
end
