# Configuration reference

Every option in the `:tinfoil` keyword of `project/0` in `mix.exs`.
The only required key is `:targets`; everything else has a sensible
default.

```elixir
tinfoil: [
  # Required. Targets to build.
  targets: [:darwin_arm64, :linux_x86_64],

  # How the packed executable starts. One of:
  #   entry: MyCli.CLI     -- call MyCli.CLI.main/1 with the user's argv
  #   application: :my_app -- start the app, wait for VM shutdown
  #   service: :mix        -- run `bin/<release> start` in the foreground
  # Left out, the packer starts the application when the app and
  # release share a name.
  start: [entry: MyCli.CLI],

  # Optional packer settings, all unset by default:
  #   min_macos    -- minimum macOS version, such as "14.0" (macOS only)
  #   strip_debug  -- strip debug symbols (Linux only; the Alpine
  #                   builds turn it on)
  #   allow        -- extra directories the packer may bundle native
  #                   libraries from
  allow: ["/opt/vendor/lib"],

  # Optional: user-defined targets merged on top of the built-in
  # matrix. Each entry needs :runner, :triple, :archive_ext and
  # :os_family, and may set :toolchain (:setup_beam or :alpine,
  # default :setup_beam).
  extra_targets: %{},

  # Optional: put targets that share a runner and toolchain into one
  # CI job that builds them in turn. Every built-in target has its own
  # runner, so this only matters with extra targets. Defaults to
  # false -- one job per target.
  single_runner_per_os: false,

  # Regex matched against the git tag to auto-mark a release as
  # prerelease. Default covers -rc / -beta / -alpha; override if you
  # use different conventions. See the caveat about Homebrew / Scoop
  # skip logic under "Release channels" in the distribution guide.
  prerelease_pattern: ~r/-(rc|beta|alpha)(\.|$)/,

  # Archive naming template. Interpolations: {app}, {version}, {target}.
  archive_name: "{app}-{version}-{target}",
  archive_format: :tar_gz,

  # What event the generated workflow fires on, and therefore who owns
  # the GitHub Release.
  #
  #   :tag_push (default) -- `on: push: tags: ["v*"]`. Tinfoil creates
  #     the release and generates its notes.
  #   :release_published  -- `on: release: types: [published]`. Another
  #     tool (release-please, changesets) creates the release and
  #     tinfoil only attaches assets, leaving the body, prerelease
  #     flag, and draft state untouched.
  #   :workflow_call      -- `on: workflow_call:` + `workflow_dispatch:`.
  #     Your release workflow invokes this one directly with `uses:`,
  #     in the same run.
  #
  # Both non-default triggers attach assets to the existing release.
  # With :workflow_call, pass publish_draft: true to publish an existing
  # draft after verifying the uploads. github.draft applies to tag pushes.
  #
  # Reach for :workflow_call when a stock release-please setup never
  # triggers anything: GitHub does not start workflow runs from events
  # created with the default GITHUB_TOKEN, so neither the tag push nor
  # the release publish fires, silently. Being called directly avoids
  # event attribution entirely. See the release-please guide.
  trigger: :tag_push,

  # GitHub Release configuration. :repo is inferred from
  # `git remote get-url origin` if omitted.
  github: [
    repo: "owner/my_cli",
    draft: false
  ],

  # Homebrew formula generation. Requires auth material for the tap
  # repo -- either HOMEBREW_TAP_TOKEN (PAT) or an SSH deploy key.
  homebrew: [
    enabled: true,
    tap: "owner/homebrew-tap",
    formula_name: "my_cli",                      # defaults to the app name
    auth: :token,                                # or :deploy_key (default :token)
    token_secret: "HOMEBREW_TAP_TOKEN",          # GitHub secret name for the PAT
    deploy_key_secret: "HOMEBREW_TAP_DEPLOY_KEY" # GitHub secret name for the SSH key
  ],

  # Scoop manifest generation (Windows). Same auth model as Homebrew.
  # Requires :windows_x86_64 in :targets.
  scoop: [
    enabled: true,
    bucket: "owner/scoop-bucket",
    manifest_name: "my_cli",                    # defaults to the app name
    auth: :token,                               # or :deploy_key (default :token)
    token_secret: "SCOOP_BUCKET_TOKEN",         # GitHub secret name for the PAT
    deploy_key_secret: "SCOOP_BUCKET_DEPLOY_KEY"
  ],

  # Shell installer script.
  installer: [
    enabled: true,
    install_dir: "~/.local/bin"
  ],

  checksums: :sha256,

  # GitHub build provenance attestations on every uploaded artifact.
  # Defaults to true; set false to opt out (which also drops the
  # `id-token: write` and `attestations: write` permissions from the
  # generated workflow).
  attestations: true,

  # Extra files to bundle alongside the binary in every archive.
  # Bare strings use the same relative path inside the archive; a
  # source/dest map places the file at a custom location.
  extra_artifacts: [
    "LICENSE",
    %{source: "man/myapp.1", dest: "share/man/man1/myapp.1"}
  ],

  ci: [
    provider: :github_actions,
    # Both are auto-detected if not set, and the values below are
    # only the fallbacks used when detection fails:
    #
    #   elixir_version  System.version(), as MAJOR.MINOR
    #   otp_version     System.otp_release()
    #
    # Elixir and OTP both come from the machine running
    # `mix tinfoil.generate`, so the pair is always one that actually
    # exists. The project's `:elixir` requirement is deliberately not
    # used: `~> 1.17` says which Elixir versions may *consume* the
    # library, which for a library is often several minor versions
    # below what you build releases with, and pairing that floor with
    # the running OTP produced combinations setup-beam cannot resolve.
    #
    # Run `mix tinfoil.plan` to see the resolved values before you tag.
    elixir_version: "1.19",
    otp_version: "28",

    # Image for the Linux builds, which run inside Alpine so the
    # release carries musl and runs on any distribution. Defaults to
    # the official image for the versions above.
    alpine_image: "elixir:1.19-otp-28-alpine",

    # Optional build-runner overrides by target.
    runners: %{darwin_arm64: "macos-26"},

    # Optional source toolchain for macOS. The script receives an install
    # prefix and puts its toolchain in otp/bin and elixir/bin there.
    macos_source: [script: "scripts/build_macos_toolchain.sh", prefix: "tinfoil-beam"],

    # Optional smoke script in a separate job. It receives the downloaded
    # artifact directory, including archives and their .sha256 sidecars.
    verify: "scripts/verify_release.sh",
    verify_runners: %{"macos-26" => "macos-15"}
  ]
]
```

## How it's loaded

The generated workflow fetches dependencies and builds configured
macOS source toolchains fresh on each run. This keeps release artifacts
independent of shared CI caches. Archive configuration can read
`TINFOIL_MACOS_PREFIX` during that build, for example to include a
dependency's license. Set `min_macos` to check the deployment target of
the finished executable.
The smoke script runs without a BEAM toolchain installed by Tinfoil and
receives the build entry's targets in `TINFOIL_TARGETS`.

`Tinfoil.Config.load/1` reads the keyword, validates it, and
auto-detects a handful of values (Elixir and OTP versions, GitHub
repo) when they aren't set. Anything invalid returns an error at
plan time rather than at CI time.

## Regenerating after changes

After editing the `:tinfoil` keyword, run:

```sh
mix tinfoil.generate
```

This rewrites `.github/workflows/release.yml` and any enabled
installer / formula / manifest templates. Commit the regenerated
files.

Tinfoil version bumps usually don't require regeneration -- the
workflow invokes `mix tinfoil.build` and `mix tinfoil.publish`
directly, so logic changes take effect the next CI run. Regenerate
when the workflow template itself changes between tinfoil versions.
