defmodule Tinfoil.ProjectEditor do
  @moduledoc """
  Splice tinfoil wiring into a `mix.exs` that was produced by `mix new`. The edits are intentionally string-based (not AST
  rewrites) so user formatting, comments, and layout are preserved.

  The module exports one splicer per concern:

    * `insert_tinfoil_dep/2`       — `{:tinfoil, "~> X", runtime: false}`
    * `insert_tinfoil_config/3`    — `tinfoil: [targets: [...], start: [...]]` in `project/0`

  Every splicer is idempotent: if the target is already present, the
  source is returned unchanged with an `:already_present` status.

  If a splicer can't find its anchor -- typically because the user
  customized the file beyond the `mix new` shape -- the caller gets
  `{:error, reason}` and should print a snippet for manual paste
  rather than guessing.
  """

  @type status :: :inserted | :already_present

  @doc """
  Insert `{:tinfoil, "~> <version>", runtime: false}` as the first
  element of `deps/0`.
  """
  @spec insert_tinfoil_dep(String.t(), String.t()) ::
          {:ok, String.t(), status()} | {:error, :deps_anchor_not_found}
  def insert_tinfoil_dep(source, tinfoil_version) do
    insert_dep_if_missing(
      source,
      ~r/\{\s*:tinfoil\s*,/,
      ~s({:tinfoil, "~> #{tinfoil_version}", runtime: false})
    )
  end

  @doc """
  Back-compat alias for `insert_tinfoil_dep/2`. Kept because earlier
  callers used the shorter name.
  """
  @spec insert_dep(String.t(), String.t()) ::
          {:ok, String.t(), status()} | {:error, :deps_anchor_not_found}
  def insert_dep(source, tinfoil_version), do: insert_tinfoil_dep(source, tinfoil_version)

  @doc """
  Insert a minimal `:tinfoil` config block into `project/0`, right
  after the `deps: deps()` line.
  """
  @spec insert_tinfoil_config(String.t(), [atom()], String.t() | nil) ::
          {:ok, String.t(), status()} | {:error, :project_anchor_not_found}
  def insert_tinfoil_config(source, targets, entry \\ nil)
      when is_list(targets) and targets != [] do
    if already_has_tinfoil_config?(source) do
      {:ok, source, :already_present}
    else
      regex = ~r/([ \t]*)deps:\s*deps\(\),?(\n)/

      if Regex.match?(regex, source) do
        replacer = &replace_deps_line(&1, &2, &3, targets, entry)
        {:ok, Regex.replace(regex, source, replacer), :inserted}
      else
        {:error, :project_anchor_not_found}
      end
    end
  end

  ## ───────────────────── internals ─────────────────────

  # Inject a single `{:name, ...}` entry as the first element of deps/0
  # unless a matching entry is already present. Indentation of the
  # existing `[` is preserved on the injected line.
  defp insert_dep_if_missing(source, existing_regex, entry) do
    if Regex.match?(existing_regex, source) do
      {:ok, source, :already_present}
    else
      deps_regex = ~r/(defp\s+deps\s+do\s*\n)([ \t]*)\[/

      if Regex.match?(deps_regex, source) do
        replacement = "\\1\\2[\n\\2  #{entry},"
        {:ok, Regex.replace(deps_regex, source, replacement, global: false), :inserted}
      else
        {:error, :deps_anchor_not_found}
      end
    end
  end

  defp replace_deps_line(_full, indent, newline, targets, entry) do
    indent <> "deps: deps()," <> newline <> render_config_block(targets, entry, indent)
  end

  defp already_has_tinfoil_config?(source) do
    Regex.match?(~r/\btinfoil:\s*\[/, source)
  end

  defp render_config_block(targets, nil, indent) do
    """
    #{indent}tinfoil: [
    #{indent}  targets: #{inspect(targets, limit: :infinity)}
    #{indent}]
    """
  end

  defp render_config_block(targets, entry, indent) do
    """
    #{indent}tinfoil: [
    #{indent}  targets: #{inspect(targets, limit: :infinity)},
    #{indent}  start: [entry: #{entry}]
    #{indent}]
    """
  end
end
