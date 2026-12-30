defmodule Tinfoil.PublishTest do
  use ExUnit.Case, async: false

  alias Tinfoil.{Archive, Config, Publish}

  defp build_config do
    project = [
      app: :my_cli,
      version: "1.2.3",
      package: [licenses: ["MIT"]],
      releases: [
        my_cli: [
          steps: [:assemble]
        ]
      ],
      tinfoil: [targets: [:darwin_arm64, :linux_x86_64]]
    ]

    {:ok, config} = Config.load(project)
    %{config | github: %{config.github | repo: "owner/my_cli"}}
  end

  # A Plug that stands in for api.github.com + uploads.github.com.
  # Records every received request for assertions.
  defp github_stub(test_pid) do
    fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {:request, conn.method, conn.request_path, conn.query_string, body, conn.req_headers}
      )

      cond do
        conn.method == "POST" and conn.request_path == "/repos/owner/my_cli/releases" ->
          release = %{
            "id" => 42,
            "draft" => true,
            "prerelease" => Jason.decode!(body)["prerelease"],
            "html_url" => "https://github.com/owner/my_cli/releases/tag/v1.2.3",
            "upload_url" =>
              "https://test.invalid/repos/owner/my_cli/releases/42/assets{?name,label}"
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.resp(201, Jason.encode!(release))

        conn.method == "GET" and conn.request_path == "/repos/owner/my_cli/releases" ->
          respond_json(conn, 200, List.wrap(Process.get(:existing_draft)))

        conn.method == "GET" and
          conn.request_path == "/repos/owner/my_cli/releases/tags/v1.2.3" and
            Process.get(:existing_public) ->
          respond_json(conn, 200, Process.get(:existing_public))

        true ->
          asset_response(conn, body, 42)
      end
    end
  end

  defp stub_req(test_pid) do
    Req.new(
      base_url: "https://test.invalid",
      plug: github_stub(test_pid),
      headers: [
        {"accept", "application/vnd.github+json"},
        {"authorization", "Bearer fake-token"}
      ]
    )
  end

  # Plug that emulates GitHub's "release already exists" state. The first
  # POST to /releases returns 422 with the real error shape; a GET by tag
  # returns the existing release; a DELETE on the existing release is a
  # no-op; a second POST after delete returns 201 (handled via the
  # :release_deleted process dict flag — Req's plug option runs in-process,
  # so self() / Process.put stay inside the test).
  defp conflicting_stub(test_pid) do
    fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {:request, conn.method, conn.request_path, conn.query_string, body}
      )

      dispatch_conflicting(conn.method, conn.request_path, conn, body)
    end
  end

  defp dispatch_conflicting("POST", "/repos/owner/my_cli/releases", conn, _body) do
    if Process.get(:release_deleted, false) do
      respond_json(conn, 201, %{
        "id" => 99,
        "draft" => true,
        "html_url" => "https://github.com/owner/my_cli/releases/tag/v1.2.3",
        "upload_url" => "https://test.invalid/repos/owner/my_cli/releases/99/assets{?name,label}"
      })
    else
      respond_json(conn, 422, %{
        "message" => "Validation Failed",
        "errors" => [
          %{"resource" => "Release", "code" => "already_exists", "field" => "tag_name"}
        ]
      })
    end
  end

  defp dispatch_conflicting("GET", "/repos/owner/my_cli/releases/tags/v1.2.3", conn, _body) do
    respond_json(conn, 200, %{"id" => 7, "tag_name" => "v1.2.3"})
  end

  defp dispatch_conflicting("DELETE", "/repos/owner/my_cli/releases/7", conn, _body) do
    Process.put(:release_deleted, true)
    Plug.Conn.resp(conn, 204, "")
  end

  defp dispatch_conflicting(_method, _path, conn, body), do: asset_response(conn, body, 99)

  defp asset_response(conn, body, id) do
    release = "/repos/owner/my_cli/releases/#{id}"
    assets = release <> "/assets"
    latest = "/repos/owner/my_cli/releases/latest"
    key = {:uploaded, id}

    case {conn.method, conn.request_path} do
      {"POST", ^assets} ->
        name = URI.decode_query(conn.query_string)["name"]
        hash = Base.encode16(:crypto.hash(:sha256, body), case: :lower)
        asset = %{"name" => name, "state" => "uploaded", "digest" => "sha256:#{hash}"}
        Process.put(key, [asset | Process.get(key, [])])
        respond_json(conn, 201, asset)

      {"GET", ^assets} ->
        uploaded = Process.get(key, []) |> corrupt_assets(Process.get(:bad_upload))
        respond_json(conn, 200, uploaded)

      {"GET", ^latest} ->
        if tag = Process.get(:latest_tag) do
          respond_json(conn, 200, %{"tag_name" => tag})
        else
          respond_json(conn, 404, %{})
        end

      {"PATCH", ^release} ->
        respond_json(conn, 200, %{
          "id" => id,
          "draft" => false,
          "html_url" => "https://github.com/owner/my_cli/releases"
        })

      {"DELETE", "/repos/owner/my_cli/releases/assets/17"} ->
        Process.put(key, Enum.reject(Process.get(key, []), &(&1["id"] == 17)))
        Plug.Conn.resp(conn, 204, "")

      _ ->
        Plug.Conn.resp(conn, 404, "not found")
    end
  end

  defp corrupt_assets(assets, :missing), do: Enum.take(assets, 1)

  defp corrupt_assets([asset | rest], :digest),
    do: [Map.put(asset, "digest", "sha256:wrong") | rest]

  defp corrupt_assets(assets, nil), do: assets

  defp archive(input, name, bytes) do
    path = Path.join(input, name)
    File.write!(path, bytes)
    Archive.sha256(path)
  end

  defp respond_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp conflicting_req(test_pid) do
    Req.new(
      base_url: "https://test.invalid",
      plug: conflicting_stub(test_pid),
      headers: [{"authorization", "Bearer fake-token"}]
    )
  end

  describe "publish/2 happy path" do
    @tag :tmp_dir
    test "creates a release and uploads every archive + checksum", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)

      {digest, _} = archive(input, "my_cli-1.2.3-aarch64-apple-darwin.tar.gz", "arm64-bytes")
      archive(input, "my_cli-1.2.3-x86_64-unknown-linux-musl.tar.gz", "linux-bytes")

      config = build_config()

      assert {:ok, result} =
               Publish.publish(config,
                 input_dir: input,
                 tag: "v1.2.3",
                 req: stub_req(self())
               )

      assert result.release_id == 42
      assert result.mode == :create
      assert result.html_url =~ "owner/my_cli/releases"

      assert Enum.sort(result.uploaded) == [
               "checksums-sha256.txt",
               "my_cli-1.2.3-aarch64-apple-darwin.tar.gz",
               "my_cli-1.2.3-x86_64-unknown-linux-musl.tar.gz"
             ]

      # Combined checksums file was written before upload
      assert File.exists?(Path.join(input, "checksums-sha256.txt"))

      assert File.read!(Path.join(input, "checksums-sha256.txt")) =~
               "#{digest}  my_cli-1.2.3-aarch64-apple-darwin.tar.gz"

      # Release body was sent as JSON with the right fields
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _qs, body, _headers}
      decoded = Jason.decode!(body)
      assert decoded["tag_name"] == "v1.2.3"
      assert decoded["generate_release_notes"] == true
      assert decoded["prerelease"] == false
      assert decoded["draft"] == true

      requests =
        Stream.repeatedly(fn ->
          receive do
            {:request, method, path, _, _, _} -> {method, path}
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)

      assert requests == [
               {"POST", "/repos/owner/my_cli/releases/42/assets"},
               {"POST", "/repos/owner/my_cli/releases/42/assets"},
               {"POST", "/repos/owner/my_cli/releases/42/assets"},
               {"GET", "/repos/owner/my_cli/releases/42/assets"},
               {"GET", "/repos/owner/my_cli/releases/latest"},
               {"PATCH", "/repos/owner/my_cli/releases/42"}
             ]
    end

    @tag :tmp_dir
    test "streams asset uploads with explicit content-length", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)

      # 200KB is larger than the 64KB streaming chunk, so the upload path
      # must actually iterate the File.Stream rather than rely on a single read.
      big_bytes = :crypto.strong_rand_bytes(200_000)
      archive(input, "my_cli-1.2.3-aarch64-apple-darwin.tar.gz", big_bytes)

      {:ok, _} =
        Publish.publish(build_config(),
          input_dir: input,
          tag: "v1.2.3",
          req: stub_req(self())
        )

      # Drop the release-creation request
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _, _, _}

      # The large archive upload round-trips byte-for-byte and carries a
      # content-length header matching the on-disk size.
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases/42/assets", _qs, ^big_bytes,
                      headers}

      assert {"content-length", "200000"} in headers
    end

    @tag :tmp_dir
    test "auto-detects prerelease tags like v1.0.0-rc.1", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)
      archive(input, "x.tar.gz", "x")

      {:ok, _} =
        Publish.publish(build_config(),
          input_dir: input,
          tag: "v1.0.0-rc.1",
          req: stub_req(self())
        )

      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _, body, _}
      assert Jason.decode!(body)["prerelease"] == true
      assert_receive {:request, "PATCH", "/repos/owner/my_cli/releases/42", _, body, _}
      assert Jason.decode!(body)["make_latest"] == "false"
      refute_received {:request, "GET", "/repos/owner/my_cli/releases/latest", _, _, _}
    end
  end

  describe "verified draft promotion" do
    @describetag :tmp_dir
    setup %{tmp_dir: input} do
      {digest, _} = archive(input, "my_cli.tar.gz", "archive bytes")

      [
        input: input,
        digest: digest,
        opts: [input_dir: input, tag: "v1.2.3", req: stub_req(self())]
      ]
    end

    test "leaves the release in draft if an asset is missing or its digest differs", %{opts: opts} do
      for issue <- [:missing, :digest] do
        Process.delete({:uploaded, 42})
        Process.put(:bad_upload, issue)

        assert Publish.publish(build_config(), opts) == {:error, :release_assets_do_not_match}
        assert_received {:request, "GET", "/repos/owner/my_cli/releases/42/assets", _, _, _}
        refute_received {:request, "PATCH", _, _, _, _}
      end
    end

    test "rejects a missing local sidecar before creating a draft", %{opts: opts, input: input} do
      File.rm!(Path.join(input, "my_cli.tar.gz.sha256"))

      assert Publish.publish(build_config(), opts) == {:error, :invalid_checksum_manifest}

      assert Publish.publish(build_config(), [dry_run: true] ++ opts) ==
               {:error, :invalid_checksum_manifest}

      refute_received {:request, _, _, _, _, _}
    end

    test "verifies assets while keeping an explicit draft unpublished", %{opts: opts} do
      assert {:ok, _} = Publish.publish(build_config(), [draft: true] ++ opts)
      assert_received {:request, "GET", "/repos/owner/my_cli/releases/42/assets", _, _, _}
      refute_received {:request, "PATCH", _, _, _, _}
    end

    test "publishes older stable versions without changing latest", %{opts: opts} do
      Process.put(:latest_tag, "v1.3.0")

      assert {:ok, _} = Publish.publish(build_config(), opts)
      assert_received {:request, "PATCH", "/repos/owner/my_cli/releases/42", _, body, _}
      assert Jason.decode!(body) == %{"draft" => false, "make_latest" => "false"}
    end

    test "retrying promotion for an already published release only verifies its assets", %{
      opts: opts
    } do
      assert {:ok, _} = Publish.publish(build_config(), opts)
      Process.put(:existing_public, %{"id" => 42, "draft" => false})

      assert {:ok, _} =
               Publish.publish(build_config(), [attach: true, promote: true] ++ opts)

      assert_received {:request, "PATCH", "/repos/owner/my_cli/releases/42", _, _, _}
      refute_received {:request, "PATCH", _, _, _, _}
      refute_received {:request, "DELETE", _, _, _, _}
    end

    test "resumes a draft, reusing verified assets and replacing a partial upload", %{
      opts: opts,
      digest: digest
    } do
      assets = [
        %{
          "id" => 16,
          "name" => "my_cli.tar.gz",
          "state" => "uploaded",
          "digest" => "sha256:#{digest}"
        },
        %{"id" => 17, "name" => "checksums-sha256.txt", "state" => "starter"}
      ]

      Process.put(:existing_draft, %{
        "id" => 42,
        "tag_name" => "v1.2.3",
        "draft" => true,
        "prerelease" => false,
        "assets" => assets,
        "upload_url" => "https://test.invalid/repos/owner/my_cli/releases/42/assets{?name,label}"
      })

      Process.put({:uploaded, 42}, assets)
      Process.put(:latest_tag, "v1.2.2")

      assert {:ok, %{mode: :attach}} =
               Publish.publish(build_config(), [attach: true, promote: true] ++ opts)

      assert_received {:request, "GET", "/repos/owner/my_cli/releases/tags/v1.2.3", _, _, _}
      assert_received {:request, "GET", "/repos/owner/my_cli/releases", _, _, _}
      assert_received {:request, "DELETE", "/repos/owner/my_cli/releases/assets/17", _, _, _}

      assert_received {:request, "POST", "/repos/owner/my_cli/releases/42/assets",
                       "name=checksums-sha256.txt", _, _}

      refute_received {:request, "POST", _, _, _, _}
      assert_received {:request, "PATCH", "/repos/owner/my_cli/releases/42", _, body, _}
      assert Jason.decode!(body) == %{"draft" => false, "make_latest" => "true"}
    end
  end

  describe "publish/2 error paths" do
    test "errors when :repo is unresolved in config" do
      config = build_config()
      config = %{config | github: %{config.github | repo: nil}}

      assert {:error, msg} =
               Publish.publish(config, tag: "v1.2.3", req: stub_req(self()))

      assert msg =~ "repo"
    end

    @tag :tmp_dir
    test "errors when the input dir does not exist", %{tmp_dir: tmp} do
      assert {:error, {:missing_input_dir, _}} =
               Publish.publish(build_config(),
                 input_dir: Path.join(tmp, "nope"),
                 tag: "v1.2.3",
                 req: stub_req(self())
               )
    end

    test "errors when no tag is provided and GITHUB_REF_NAME is unset" do
      System.delete_env("GITHUB_REF_NAME")

      assert {:error, :missing_tag} =
               Publish.publish(build_config(), req: stub_req(self()))
    end
  end

  describe "publish/2 existing release handling" do
    setup do
      Process.delete(:release_deleted)
      :ok
    end

    @tag :tmp_dir
    test "returns :release_already_exists_no_replace when a release exists and replace is false",
         %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)
      archive(input, "x.tar.gz", "x")

      assert {:error, :release_already_exists_no_replace} =
               Publish.publish(build_config(),
                 input_dir: input,
                 tag: "v1.2.3",
                 req: conflicting_req(self())
               )

      # Verify we did attempt the POST but never the GET/DELETE
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _, _}
      refute_receive {:request, "GET", _, _, _}, 100
      refute_receive {:request, "DELETE", _, _, _}, 100
    end

    @tag :tmp_dir
    test "with replace: true finds, deletes, and recreates the release", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)
      archive(input, "y.tar.gz", "y")

      assert {:ok, result} =
               Publish.publish(build_config(),
                 input_dir: input,
                 tag: "v1.2.3",
                 replace: true,
                 req: conflicting_req(self())
               )

      # Second POST succeeded and we got the post-delete release id back
      assert result.release_id == 99
      assert result.mode == :replace

      # Verify the full GET → DELETE → POST sequence happened
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _, _}
      assert_receive {:request, "GET", "/repos/owner/my_cli/releases/tags/v1.2.3", _, _}
      assert_receive {:request, "DELETE", "/repos/owner/my_cli/releases/7", _, _}
      assert_receive {:request, "POST", "/repos/owner/my_cli/releases", _, _}
    end

    @tag :tmp_dir
    test "non-422 create errors are propagated regardless of replace flag", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)
      archive(input, "z.tar.gz", "z")

      # This stub returns 500 for every POST to /releases — replace should
      # not kick in because the error isn't "already_exists"
      internal_error_req =
        Req.new(
          base_url: "https://test.invalid",
          plug: fn conn ->
            if conn.method == "POST" and conn.request_path == "/repos/owner/my_cli/releases" do
              Plug.Conn.resp(conn, 500, "boom")
            else
              Plug.Conn.resp(conn, 404, "not found")
            end
          end,
          headers: [{"authorization", "Bearer fake-token"}]
        )

      assert {:error, {:create_release_failed, 500, _}} =
               Publish.publish(build_config(),
                 input_dir: input,
                 tag: "v1.2.3",
                 replace: true,
                 req: internal_error_req
               )
    end
  end

  describe "publish/2 retry behavior" do
    @tag :tmp_dir
    test "retries a transient 5xx on create release and succeeds on the next attempt",
         %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)
      archive(input, "r.tar.gz", "r")

      Process.put(:create_count, 0)

      req = retrying_req(self())

      assert {:ok, result} =
               Publish.publish(build_config(),
                 input_dir: input,
                 tag: "v1.2.3",
                 req: req
               )

      assert result.release_id == 123

      # Two or more calls to POST /releases means the retry ran. (A single
      # call would mean no retry, which would fail the publish on the 500.)
      assert Process.get(:create_count) >= 2
    end
  end

  defp retrying_req(test_pid) do
    Req.new(
      base_url: "https://test.invalid",
      plug: fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path})
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        dispatch_retrying(conn.method, conn.request_path, conn, body)
      end,
      headers: [{"authorization", "Bearer fake-token"}],
      retry: :transient,
      max_retries: 3,
      retry_delay: fn _ -> 0 end
    )
  end

  defp dispatch_retrying("POST", "/repos/owner/my_cli/releases", conn, _body) do
    n = Process.get(:create_count, 0)
    Process.put(:create_count, n + 1)

    if n == 0 do
      Plug.Conn.resp(conn, 500, "transient boom")
    else
      respond_json(conn, 201, %{
        "id" => 123,
        "draft" => true,
        "html_url" => "https://github.com/owner/my_cli/releases/tag/v1.2.3",
        "upload_url" => "https://test.invalid/repos/owner/my_cli/releases/123/assets{?name,label}"
      })
    end
  end

  defp dispatch_retrying(_method, _path, conn, body), do: asset_response(conn, body, 123)

  describe "publish/2 dry-run" do
    @tag :tmp_dir
    test "can require the exact archive names from the target plan", %{tmp_dir: input} do
      config = build_config()
      [present, missing] = Enum.map(config.targets, &Config.archive_filename(config, &1))
      archive(input, present, "target one")
      archive(input, "other.zip", "not a planned asset")
      opts = [dry_run: true, require_all: true, input_dir: input, tag: "v1.2.3"]

      assert {:error, {:release_archive_set_mismatch, [^missing], ["other.zip"]}} =
               Publish.publish(config, opts)

      File.rm!(Path.join(input, "other.zip"))
      File.rm!(Path.join(input, "other.zip.sha256"))
      archive(input, missing, "target two")

      assert {:ok, %{assets: assets}} = Publish.publish(config, opts)

      assert Enum.sort(Enum.map(assets, & &1.name)) ==
               Enum.sort([present, missing, "checksums-sha256.txt"])
    end

    @tag :tmp_dir
    test "returns a preview without touching GitHub", %{tmp_dir: tmp} do
      input = Path.join(tmp, "artifacts")
      File.mkdir_p!(input)

      archive(input, "my_cli-1.2.3-aarch64-apple-darwin.tar.gz", "arm64")

      # Purposely omit `:req` — dry-run should never build one.
      {:ok, preview} =
        Publish.publish(build_config(),
          input_dir: input,
          tag: "v1.2.3",
          dry_run: true
        )

      assert preview.dry_run == true
      assert preview.repo == "owner/my_cli"
      assert preview.tag == "v1.2.3"
      assert preview.prerelease == false
      assert preview.draft == false

      assert Enum.any?(preview.assets, fn a ->
               a.name == "my_cli-1.2.3-aarch64-apple-darwin.tar.gz"
             end)
    end
  end

  describe "prerelease?/2" do
    @default_pattern ~r/-(rc|beta|alpha)(\.|$)/

    test "matches common prerelease tags with the default pattern" do
      assert Publish.prerelease?("v1.0.0-rc.1", @default_pattern)
      assert Publish.prerelease?("v0.5-beta", @default_pattern)
      assert Publish.prerelease?("1.2.3-alpha", @default_pattern)
    end

    test "does not match stable tags" do
      refute Publish.prerelease?("v1.0.0", @default_pattern)
      refute Publish.prerelease?("1.2.3", @default_pattern)
    end

    test "honors a custom pattern" do
      custom = ~r/-(dev|nightly)(\.|$)/
      assert Publish.prerelease?("v1.0.0-dev", custom)
      assert Publish.prerelease?("v1.0.0-nightly.5", custom)
      refute Publish.prerelease?("v1.0.0-rc.1", custom)
    end
  end
end
