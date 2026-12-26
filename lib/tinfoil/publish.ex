defmodule Tinfoil.Publish do
  @moduledoc """
  Create a GitHub Release and upload archive assets to it.

  Tinfoil's own replacement for `softprops/action-gh-release` in the
  generated workflow. It uses [`Req`](https://hex.pm/packages/req) to
  talk to GitHub's REST API directly, so the release lifecycle
  (create a draft → upload and verify assets → publish) happens inside
  the tool rather than inside CI-specific third-party actions.

  The generated workflow calls this module via `mix tinfoil.publish`
  once, after the build matrix finishes, on a single `ubuntu-latest`
  runner.

  Homebrew formula publishing is handled separately by
  `Tinfoil.Homebrew` -- the generated workflow runs
  `mix tinfoil.homebrew` in a follow-up job once the GitHub Release
  exists.
  """

  alias Tinfoil.{Archive, Config}

  @github_api "https://api.github.com"

  # Default request timeouts and retry policy for the GitHub API client.
  # Asset uploads in particular can be 50+ MB on slow CI networks, so the
  # default 15s receive_timeout is too short. retry: :transient retries on
  # 408/429/500/502/503/504 and transport errors across all HTTP methods
  # (including POSTs). The duplicate-POST edge case a retry could cause is
  # already covered by the existing "release already exists" handling and
  # --replace escape hatch.
  @receive_timeout :timer.minutes(5)
  @pool_timeout :timer.seconds(30)
  # Stream assets in 64 KiB chunks to keep memory use bounded.
  @upload_chunk_bytes 64 * 1024

  @type opts :: [
          input_dir: Path.t(),
          tag: String.t() | nil,
          draft: boolean() | nil,
          replace: boolean() | nil,
          attach: boolean() | nil,
          promote: boolean() | nil,
          require_all: boolean() | nil,
          dry_run: boolean() | nil,
          req: Req.Request.t() | nil
        ]

  @typedoc """
  How `publish/2` obtains the release it uploads to.

    * `:create` -- create a new release for the tag (default)
    * `:attach` -- upload to a release something else already created
    * `:replace` -- delete the existing release and create a fresh one
  """
  @type mode :: :create | :attach | :replace

  @type result :: %{
          mode: mode(),
          release_id: integer(),
          html_url: String.t(),
          uploaded: [String.t()]
        }

  @type preview :: %{
          dry_run: true,
          repo: String.t(),
          tag: String.t(),
          mode: mode(),
          draft: boolean(),
          prerelease: boolean(),
          replace: boolean(),
          attach: boolean(),
          promote: boolean(),
          assets: [%{name: String.t(), path: Path.t(), size: non_neg_integer()}]
        }

  @typedoc """
  Known error atoms returned by `publish/2`. Callers can pattern-match
  on these; the catch-all is `{:error, term()}` for unexpected failures.

    * `:missing_github_token` -- no `GITHUB_TOKEN` / `GH_TOKEN` env var
    * `:missing_tag` -- no tag given and `GITHUB_REF_NAME` is unset
    * `:release_already_exists_no_replace` -- release for the tag
      already exists and neither `attach: true` nor `replace: true`
      was passed
    * `:release_not_found_for_attach` -- `attach: true` was passed but
      no release exists for the tag
    * `:attach_and_replace` -- both `attach: true` and `replace: true`
      were passed; they are mutually exclusive
    * `:promote_requires_attach` -- promotion was requested without attach mode
    * `:invalid_checksum_manifest` -- local sidecars do not match the archives
    * `:release_assets_do_not_match` -- GitHub's asset list or digests do not
      match the local set
    * `{:github_release_failed, operation, status, body}` -- GitHub rejected
      a verification or promotion request
    * `{:github_release_error, operation, reason}` -- transport failure during
      verification or promotion
    * `{:missing_input_dir, dir}` -- input directory doesn't exist
    * `{:create_release_failed, status, body}` -- GitHub API refused
      the release create (non-201, non-422)
    * `{:find_release_failed, status, body}` -- lookup for existing
      release during `--replace` failed
    * `{:delete_release_failed, status, body}` -- delete during
      `--replace` failed
    * `{:upload_failed, name, status, body}` -- asset upload returned
      non-2xx
    * `{:create_release_error, reason}` -- transport failure (no HTTP
      response) while creating the release
    * `{:find_release_error, reason}` -- transport failure while
      looking up the existing release during `--replace`
    * `{:delete_release_error, reason}` -- transport failure while
      deleting the existing release during `--replace`
    * `{:upload_error, name, reason}` -- asset upload transport failure
    * `"... :github :repo is unresolved ..."` (string) -- the tinfoil
      `github.repo` config isn't set and couldn't be inferred from git
  """
  @type error ::
          :missing_github_token
          | :missing_tag
          | :release_already_exists_no_replace
          | :release_not_found_for_attach
          | :attach_and_replace
          | :promote_requires_attach
          | :invalid_checksum_manifest
          | :release_assets_do_not_match
          | {:release_archive_set_mismatch, [String.t()], [String.t()]}
          | {:github_release_failed, atom(), non_neg_integer(), term()}
          | {:github_release_error, atom(), term()}
          | {:missing_input_dir, Path.t()}
          | {:create_release_failed, non_neg_integer(), term()}
          | {:find_release_failed, non_neg_integer(), term()}
          | {:delete_release_failed, non_neg_integer(), term()}
          | {:upload_failed, String.t(), non_neg_integer(), term()}
          | {:create_release_error, term()}
          | {:find_release_error, term()}
          | {:delete_release_error, term()}
          | {:upload_error, String.t(), term()}
          | String.t()

  @doc """
  Publish release archives from `input_dir` (default `"artifacts"`) to
  a new GitHub Release on the repo configured in the tinfoil config.

  The set of assets uploaded is every `*.tar.gz` or `*.zip` in
  `input_dir`, plus the combined `checksums-sha256.txt` produced from
  their `.sha256` sidecars.

  New releases stay in draft until every archive and the checksum manifest
  match the SHA-256 digests reported by GitHub. Pass `draft: true` to keep
  the verified release in draft. Prereleases and older semantic versions
  preserve the current latest release.

  ## Authentication

  Requires a `GITHUB_TOKEN` environment variable (or a `GH_TOKEN`
  fallback) with `contents: write` permission on the target repo.

  ## Tag

  The tag to release against is taken from `opts[:tag]` if given,
  otherwise from the `GITHUB_REF_NAME` environment variable (which
  CI sets automatically on tag pushes). Versions matching `-rc`,
  `-beta`, or `-alpha` are auto-marked as prerelease.

  ## Existing releases

  By default, if a release for `tag` already exists, `publish/2`
  returns `{:error, :release_already_exists_no_replace}` without
  touching the existing release or its assets — failing fast is
  safer than silently clobbering something a user already shipped.

  Two escape hatches, which are mutually exclusive:

  `attach: true` (or `--attach`) uploads to the release that already
  exists and changes nothing about it — body, prerelease flag, and
  draft state are left exactly as the other tool wrote them. This is
  the mode for projects where something else owns release creation:
  release-please tags the version, creates the release, and writes the
  curated changelog as the body, and tinfoil only adds the binaries.
  It errors with `:release_not_found_for_attach` when no release
  exists, since attaching to nothing is always a mistake.

  Use `attach: true, promote: true` to finish a draft created by
  another tool or to resume an interrupted publication. Existing
  public releases in this mode are only checked for matching assets.

  `replace: true` (or `--replace`) deletes and recreates the existing
  release, which discards whatever body it had. The git tag itself is
  never touched; only the release object and its attached assets are
  removed before the new release is created. Use this for development
  and force-retag iteration loops, not for published versions.

  Attach mode only makes sense when the workflow runs *after* the
  release exists. Set `trigger: :release_published` in the tinfoil
  config so the generated workflow fires on the release event rather
  than racing it on the tag push.
  """
  @spec publish(Config.t(), opts()) ::
          {:ok, result()} | {:ok, preview()} | {:error, error() | term()}
  def publish(%Config{} = config, opts \\ []) do
    if Keyword.get(opts, :dry_run, false) do
      dry_run(config, opts)
    else
      do_publish(config, opts)
    end
  end

  defp do_publish(config, opts) do
    # Mix tasks don't auto-start their dep apps' supervision trees. Req
    # owns a built-in Finch pool named Req.Finch that must be running
    # before any request; without this call we crash with
    # `ArgumentError: unknown registry: Req.Finch`.
    {:ok, _} = Application.ensure_all_started(:req)

    input_dir = Keyword.get(opts, :input_dir, "artifacts")

    with {:ok, mode} <- fetch_mode(opts),
         {:ok, repo} <- fetch_repo(config),
         {:ok, tag} <- fetch_tag(opts),
         :ok <- ensure_input_dir(input_dir),
         {:ok, req} <- build_req(opts),
         {:ok, assets, expected} <- prepare_assets(config, input_dir, mode, opts),
         {:ok, release, resolved_mode} <- resolve_release(mode, req, repo, tag, config, opts),
         {:ok, uploaded} <- stage_assets(req, repo, release, assets, expected),
         {:ok, release} <- maybe_promote(req, repo, tag, release, promote?(mode, config, opts)) do
      {:ok,
       %{
         mode: resolved_mode,
         release_id: release["id"],
         html_url: release["html_url"],
         uploaded: uploaded
       }}
    end
  end

  # Compute everything real `publish/2` would send, without touching
  # GitHub. Still writes the combined checksums file to `input_dir`
  # because that's a side effect on the user's local tree that they
  # probably want to inspect anyway.
  defp dry_run(config, opts) do
    input_dir = Keyword.get(opts, :input_dir, "artifacts")

    with {:ok, mode} <- fetch_mode(opts),
         {:ok, repo} <- fetch_repo(config),
         {:ok, tag} <- fetch_tag(opts),
         :ok <- ensure_input_dir(input_dir),
         {:ok, assets, _expected} <- prepare_assets(config, input_dir, mode, opts) do
      asset_descriptors =
        Enum.map(assets, fn path ->
          %{name: Path.basename(path), path: path, size: File.stat!(path).size}
        end)

      {:ok,
       %{
         dry_run: true,
         repo: repo,
         tag: tag,
         mode: mode,
         draft: Keyword.get(opts, :draft, config.github[:draft] || false),
         prerelease: prerelease?(tag, config.prerelease_pattern),
         replace: mode == :replace,
         attach: mode == :attach,
         promote: promote?(mode, config, opts),
         assets: asset_descriptors
       }}
    end
  end

  ## ───────────────────── internals ─────────────────────

  defp fetch_repo(%Config{github: %{repo: nil}}),
    do: {:error, ":github :repo is unresolved — set it in :tinfoil config or push a git remote"}

  defp fetch_repo(%Config{github: %{repo: repo}}), do: {:ok, repo}

  defp fetch_token do
    case System.get_env("GITHUB_TOKEN") || System.get_env("GH_TOKEN") do
      nil -> {:error, :missing_github_token}
      "" -> {:error, :missing_github_token}
      token -> {:ok, token}
    end
  end

  defp fetch_tag(opts) do
    tag = Keyword.get(opts, :tag) || System.get_env("GITHUB_REF_NAME")

    case tag do
      nil -> {:error, :missing_tag}
      "" -> {:error, :missing_tag}
      tag -> {:ok, tag}
    end
  end

  defp ensure_input_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      {:error, {:missing_input_dir, dir}}
    end
  end

  defp list_assets(input_dir) do
    archives =
      [Path.join(input_dir, "*.tar.gz"), Path.join(input_dir, "*.zip")]
      |> Enum.flat_map(&Path.wildcard/1)

    checksums = Path.join(input_dir, "checksums-sha256.txt")

    (archives ++ [checksums])
    |> Enum.filter(&File.regular?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp build_req(opts) do
    case Keyword.get(opts, :req) do
      %Req.Request{} = req ->
        {:ok, req}

      nil ->
        with {:ok, token} <- fetch_token() do
          {:ok,
           Req.new(
             base_url: @github_api,
             headers: [
               {"accept", "application/vnd.github+json"},
               {"x-github-api-version", "2022-11-28"},
               {"authorization", "Bearer #{token}"},
               {"user-agent", "tinfoil/#{tinfoil_version()}"}
             ],
             receive_timeout: @receive_timeout,
             pool_timeout: @pool_timeout,
             retry: :transient,
             max_retries: 3
           )}
        end
    end
  end

  # `--attach` and `--replace` are opposites: one preserves the existing
  # release, the other destroys it. Silently letting one win would be a
  # quiet way to discard a changelog, so reject the combination up front,
  # before any network call.
  defp fetch_mode(opts) do
    attach? = Keyword.get(opts, :attach, false)
    replace? = Keyword.get(opts, :replace, false)

    cond do
      attach? and replace? -> {:error, :attach_and_replace}
      not attach? and opts[:promote] -> {:error, :promote_requires_attach}
      attach? -> {:ok, :attach}
      replace? -> {:ok, :replace}
      true -> {:ok, :create}
    end
  end

  defp promote?(:attach, _config, opts), do: Keyword.get(opts, :promote, false)
  defp promote?(_mode, config, opts), do: !Keyword.get(opts, :draft, config.github[:draft])

  # Attach mode never creates, so it resolves the release by tag alone.
  # The other two modes optimistically create and sort out the 422.
  defp resolve_release(:attach, req, repo, tag, _config, opts) do
    case find_release_by_tag(req, repo, tag) do
      {:ok, release} ->
        {:ok, release, :attach}

      {:error, {:find_release_failed, 404, _body}} ->
        find_draft_for_attach(req, repo, tag, opts[:promote])

      other ->
        other
    end
  end

  defp resolve_release(mode, req, repo, tag, config, _opts) do
    case create_release(req, repo, tag, config) do
      {:ok, release} ->
        {:ok, release, :create}

      {:error, {:create_release_failed, 422, body}} = err ->
        if release_already_exists?(body) do
          handle_existing_release(mode, req, repo, tag, config)
        else
          err
        end

      other ->
        other
    end
  end

  defp handle_existing_release(:replace, req, repo, tag, config) do
    with {:ok, existing} <- find_release_by_tag(req, repo, tag),
         :ok <- delete_release(req, repo, existing["id"]),
         {:ok, release} <- create_release(req, repo, tag, config) do
      {:ok, release, :replace}
    end
  end

  defp handle_existing_release(_mode, _req, _repo, _tag, _config) do
    {:error, :release_already_exists_no_replace}
  end

  defp release_already_exists?(%{"errors" => errors}) when is_list(errors) do
    Enum.any?(errors, fn err ->
      is_map(err) and err["code"] == "already_exists" and err["field"] == "tag_name"
    end)
  end

  defp release_already_exists?(_), do: false

  defp find_release_by_tag(req, repo, tag) do
    case Req.get(req, url: "/repos/#{repo}/releases/tags/#{tag}") do
      {:ok, %Req.Response{status: 200, body: release}} ->
        {:ok, release}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:find_release_failed, status, body}}

      {:error, reason} ->
        {:error, {:find_release_error, reason}}
    end
  end

  defp delete_release(req, repo, id) do
    case Req.delete(req, url: "/repos/#{repo}/releases/#{id}") do
      {:ok, %Req.Response{status: 204}} ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:delete_release_failed, status, body}}

      {:error, reason} ->
        {:error, {:delete_release_error, reason}}
    end
  end

  defp create_release(req, repo, tag, config) do
    body = %{
      tag_name: tag,
      name: tag,
      draft: true,
      prerelease: prerelease?(tag, config.prerelease_pattern),
      generate_release_notes: true
    }

    case Req.post(req, url: "/repos/#{repo}/releases", json: body) do
      {:ok, %Req.Response{status: 201, body: %{"draft" => true} = release}} ->
        {:ok, release}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:create_release_failed, status, body}}

      {:error, reason} ->
        {:error, {:create_release_error, reason}}
    end
  end

  defp prepare_assets(config, input_dir, mode, opts) do
    manifest = Archive.combined_checksums(input_dir)
    assets = list_assets(input_dir)
    verify_upload? = mode != :attach or opts[:promote] == true
    verify_local? = verify_upload? or opts[:require_all] == true

    with :ok <- require_archives(config, assets -- [manifest], opts[:require_all]),
         {:ok, expected} <- local_digests(assets, manifest, verify_local?) do
      {:ok, assets, if(verify_upload?, do: expected)}
    end
  end

  defp local_digests(assets, manifest, true), do: expected_assets(assets, manifest)
  defp local_digests(_assets, _manifest, false), do: {:ok, nil}

  defp require_archives(config, archives, true) do
    required = config.targets |> Enum.map(&Config.archive_filename(config, &1)) |> Enum.sort()
    staged = archives |> Enum.map(&Path.basename/1) |> Enum.sort()

    if required == staged do
      :ok
    else
      {:error, {:release_archive_set_mismatch, required -- staged, staged -- required}}
    end
  end

  defp require_archives(_config, _archives, _require_all), do: :ok

  defp expected_assets(assets, manifest) do
    archives = assets -- [manifest]
    checksums = Enum.map(archives, &{Path.basename(&1), asset_digest(&1)})
    contents = Enum.map_join(checksums, fn {name, hash} -> "#{hash}  #{name}\n" end)

    if checksums != [] and contents == File.read!(manifest) do
      {:ok, Map.new([{Path.basename(manifest), asset_digest(manifest)} | checksums])}
    else
      {:error, :invalid_checksum_manifest}
    end
  end

  defp asset_digest(path) do
    path
    |> chunked_stream(@upload_chunk_bytes)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp stage_assets(req, _repo, release, files, nil), do: upload_assets(req, release, files)

  defp stage_assets(req, repo, release, files, expected) do
    url = "/repos/#{repo}/releases/#{release["id"]}/assets"

    with :ok <- upload_missing(req, repo, release, files, expected),
         {:ok, assets} <- list_github_items(req, url),
         :ok <- verify_uploaded(assets, expected) do
      {:ok, Enum.map(files, &Path.basename/1)}
    end
  end

  defp upload_missing(req, repo, %{"draft" => true} = release, files, expected) do
    existing = Map.new(release["assets"] || [], &{&1["name"], &1})

    Enum.reduce_while(files, :ok, fn path, :ok ->
      name = Path.basename(path)

      case ensure_uploaded(req, repo, release["upload_url"], path, existing[name], expected[name]) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp upload_missing(_req, _repo, _published_release, _files, _expected), do: :ok

  defp ensure_uploaded(req, repo, url, path, asset, hash) do
    if asset && uploaded?(asset, hash) do
      :ok
    else
      with :ok <- delete_draft_asset(req, repo, asset),
           {:ok, _} <- upload_one(req, url, path) do
        :ok
      end
    end
  end

  defp delete_draft_asset(_req, _repo, nil), do: :ok

  defp delete_draft_asset(req, repo, %{"id" => id}) do
    case Req.delete(req, url: "/repos/#{repo}/releases/assets/#{id}") do
      {:ok, %Req.Response{status: 204}} -> :ok
      result -> github_error(:delete_draft_asset, result)
    end
  end

  defp uploaded?(asset, hash),
    do: asset["state"] == "uploaded" and asset["digest"] == "sha256:#{hash}"

  defp verify_uploaded(assets, expected) do
    if length(assets) == map_size(expected) and
         Enum.sort(Enum.map(assets, & &1["name"])) == Enum.sort(Map.keys(expected)) and
         Enum.all?(assets, &uploaded?(&1, expected[&1["name"]])) do
      :ok
    else
      {:error, :release_assets_do_not_match}
    end
  end

  # Drafts can exist before GitHub exposes them from the release-by-tag endpoint.
  defp find_draft_for_attach(req, repo, tag, true) do
    with {:ok, releases} <- list_github_items(req, "/repos/#{repo}/releases") do
      case Enum.find(releases, &(&1["draft"] and &1["tag_name"] == tag)) do
        nil -> {:error, :release_not_found_for_attach}
        release -> {:ok, release, :attach}
      end
    end
  end

  defp find_draft_for_attach(_req, _repo, _tag, _promote),
    do: {:error, :release_not_found_for_attach}

  defp list_github_items(req, url, page \\ 1) do
    case Req.get(req, url: url, params: [per_page: 100, page: page]) do
      {:ok, %Req.Response{status: 200, body: items}} when length(items) == 100 ->
        with {:ok, rest} <- list_github_items(req, url, page + 1), do: {:ok, items ++ rest}

      {:ok, %Req.Response{status: 200, body: items}} when is_list(items) ->
        {:ok, items}

      result ->
        github_error(:list_items, result)
    end
  end

  defp maybe_promote(req, repo, tag, %{"draft" => true} = release, true) do
    with {:ok, latest} <- make_latest(req, repo, tag, release["prerelease"]) do
      case Req.patch(req,
             url: "/repos/#{repo}/releases/#{release["id"]}",
             json: %{draft: false, make_latest: latest}
           ) do
        {:ok, %Req.Response{status: 200, body: %{"draft" => false} = published}} ->
          {:ok, published}

        result ->
          github_error(:promote_release, result)
      end
    end
  end

  defp maybe_promote(_req, _repo, _tag, release, _promote), do: {:ok, release}

  defp make_latest(_req, _repo, _tag, true), do: {:ok, "false"}

  defp make_latest(req, repo, tag, _prerelease) do
    case Req.get(req, url: "/repos/#{repo}/releases/latest") do
      {:ok, %Req.Response{status: 404}} ->
        {:ok, "true"}

      {:ok, %Req.Response{status: 200, body: %{"tag_name" => latest}}} ->
        with {:ok, version} <- Version.parse(String.trim_leading(tag, "v")),
             {:ok, current} <- Version.parse(String.trim_leading(latest, "v")) do
          {:ok, to_string(Version.compare(version, current) != :lt)}
        else
          :error -> {:ok, "legacy"}
        end

      result ->
        github_error(:lookup_latest, result)
    end
  end

  defp github_error(operation, {:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:github_release_failed, operation, status, body}}

  defp github_error(operation, {:error, reason}),
    do: {:error, {:github_release_error, operation, reason}}

  defp upload_assets(req, release, assets) do
    upload_template = release["upload_url"]

    Enum.reduce_while(assets, {:ok, []}, fn path, {:ok, acc} ->
      case upload_one(req, upload_template, path) do
        {:ok, name} -> {:cont, {:ok, [name | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, Enum.reverse(names)}
      other -> other
    end
  end

  defp upload_one(req, upload_template, path) do
    name = Path.basename(path)
    upload_url = String.replace(upload_template, ~r/\{\?.*\}/, "")
    size = File.stat!(path).size
    body = chunked_stream(path, @upload_chunk_bytes)

    case Req.post(req,
           url: upload_url,
           params: [name: name],
           headers: [
             {"content-type", content_type(path)},
             {"content-length", Integer.to_string(size)}
           ],
           body: body
         ) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        {:ok, name}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:upload_failed, name, status, body}}

      {:error, reason} ->
        {:error, {:upload_error, name, reason}}
    end
  end

  # Returns a Stream that reads `path` in fixed-size binary chunks. The
  # whole point is to keep large release tarballs out of memory during
  # the asset upload PUT — Req hands the stream to Finch, which writes
  # one chunk at a time. We can't use `File.stream!/3` here because its
  # arg order changed between Elixir 1.15 and 1.16+; rolling our own
  # reader is simpler than a version branch.
  defp chunked_stream(path, chunk_bytes) do
    Stream.resource(
      fn -> File.open!(path, [:read, :binary]) end,
      fn io ->
        case IO.binread(io, chunk_bytes) do
          :eof -> {:halt, io}
          data when is_binary(data) -> {[data], io}
        end
      end,
      &File.close/1
    )
  end

  defp content_type(path) do
    cond do
      String.ends_with?(path, ".tar.gz") -> "application/gzip"
      String.ends_with?(path, ".zip") -> "application/zip"
      String.ends_with?(path, ".txt") -> "text/plain"
      true -> "application/octet-stream"
    end
  end

  @doc false
  @spec prerelease?(String.t(), Regex.t()) :: boolean()
  defdelegate prerelease?(tag, pattern), to: Config

  defp tinfoil_version do
    case Application.spec(:tinfoil, :vsn) do
      nil -> "dev"
      vsn -> to_string(vsn)
    end
  end
end
