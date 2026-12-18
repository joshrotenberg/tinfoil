# Tinfoil as a standalone BEAM release packager

**Product decision · 13 December 2026**

Tinfoil’s primary command is `tinfoil pack`. It takes an assembled BEAM release and produces one executable for the same operating system and architecture. The Rust CLI uses a stock launcher on macOS and Linux for arm64 and x86-64, and on Windows x86-64 for Mix CLI releases. Keep the existing Tinfoil Hex package and its releases available during the transition. [Quick start](README.md#quick-start)

## Package an assembled release

The project’s release tool compiles the application, resolves dependencies and includes ERTS, the Erlang runtime, in the release. Give `pack` a gzip release tarball (`.tar.gz` or `.tgz`) or a directory named after the release. Both inputs must contain an executable `bin/<release>` script and `erts-*/bin/beam.smp`, with regular files and directories throughout. Run `pack` on the target platform with the matching `tinfoil-launcher` installed beside `tinfoil`.

For tarball input, `pack` extracts into a private temporary directory. Release files may appear at the archive root or inside a single enclosing directory. The active version in `releases/start_erl.data` and its `.rel` manifest identify the release, so the archive can be renamed. Directory and tarball inputs go through the same native inspection, repair and packaging steps.

For the assembled Mix release named `demo`, select `Demo.CLI.main/1` as its entry point.

```sh
mkdir -p dist
tinfoil pack _build/prod/demo-0.1.0.tar.gz --entry Demo.CLI -o dist/demo
./dist/demo echo hello
```

`pack` inspects the release’s native dependencies, stages any required library copies and edits, then embeds the compressed release in the launcher. Use `--allow DIR` for external libraries the packer needs to copy. Create the output directory outside the release and pass the filename with `-o`. Your publishing pipeline can distribute that file. On a compatible system the recipient runs it directly, using the embedded ERTS and the host’s system libraries. The launcher extracts the release to a private cache on first use.

**Mix convenience.** From a project root containing `mix.exs`, `tinfoil build` asks Mix to assemble a production release, selects an entry point using project metadata and invokes the same packer. Its default output is `dist/<release>`.

**Defer custom Rust launchers.** The original experiment demonstrated a native command that skipped extraction and a handoff to Elixir. Revisit this when an application needs to run code before the BEAM starts. The stock launcher handles extraction and handoff. The application owns argument parsing, transport selection and installer behavior. [Custom launcher experiment](https://github.com/joshrotenberg/tinfoil-spike/tree/db133f798fae40f9880cadbf5e985a822e3a84b3/examples/custom)

## Why keep Tinfoil

[Today's Tinfoil](https://github.com/joshrotenberg/tinfoil) already takes a tagged version through CI, checksums, provenance, GitHub Releases, installers, Homebrew and Scoop. Preserving that workflow gives existing users a reason to migrate. The [Burrito archive](https://github.com/burrito-elixir/burrito), [argument handling regression](https://github.com/burrito-elixir/burrito/issues/229) and [missing runtime builds](https://github.com/burrito-elixir/burrito/issues/240) make the packaging step the first thing to replace.

| Option | Consequence |
| --- | --- |
| **Pivot Tinfoil, retain the old release line** | One project can support the whole journey from build to install. Clearly label which documentation and versions apply to Mix and to the Rust CLI. |
| Keep an independent bundler and the current publisher | Useful if other tools want the bundler or migration stalls. Maintaining two configuration and release surfaces indefinitely would need a clear audience. |
| Archive Tinfoil alongside Burrito | Existing users lose a place to report distribution bugs before a replacement exists. The publishing features remain useful with other inputs. |

Use the standalone spike to evaluate the implementation without changing the live repository. Preserve the 0.2.x tags, Hex artifacts and pinned workflows. Publish the Rust tool separately from Hex, give its prereleases a distinct tag scheme, and keep a migration guide beside the old documentation. No automatic rewrites of `mix.exs` or release workflows.

**Migration gate.** Run a parallel, unpublished release of a real consumer such as `hexpm-mcp`. Compare executable behavior (especially `--transport stdio`), target names, release assets, checksums, attestations, installer behavior and upgrade paths against its current Tinfoil configuration. Exercise its existing release-please trigger and release attachment behavior. Switch defaults only after the maintainer can install, update and roll back that release. Then decide whether to freeze the legacy Hex integration or keep it as a thin adapter to the Rust CLI. Keep the main project open through the transition.

## Choosing how the release starts

`pack` records the selected launch mode in the executable. Choose it according to the release script and how the application expects to start.

| Release and entry point | Option for `tinfoil pack` | What the executable does |
| --- | --- | --- |
| Elixir CLI in a Mix release | `--entry Demo.CLI` | Calls `Demo.CLI.main(System.argv())` through Mix release `eval` and exits when the function returns. |
| Single OTP application in a Mix release | `--application my_app` | Starts the app and its dependencies through `Application.ensure_all_started/2`, then waits for the app to terminate the VM. Omitting all launch options selects the OTP app with the release name. |
| Full Mix service | `--service mix` | Boots the complete release using `bin/<release> start`. |
| Full Relx service | `--service relx` | Boots the complete release using `bin/<release> foreground`. Assemble with the stock extended start script and copied files. |

The launcher accepts a validated protocol and entry point in the bundle metadata. CLI arguments pass through to Mix eval entries. Service bundles take their runtime settings through the environment. The release’s boot scripts control startup order and VM flags. Another BEAM language can reuse a launch mode when its release tool produces the same layout and startup convention. The service tests cover cold and warm startup, runtime configuration, PID handoff and `SIGTERM` for Mix and Relx. [Runtime](crates/runtime/src/lib.rs) · [Service tests](scripts/service.sh)

## Mix project convenience

The optional `build` command recognizes a Mix project, fetches production dependencies and runs an embedded Mix task to assemble a fresh release in a temporary directory. Mix resolves the release name, which can differ from the OTP application and CLI module. The task checks compiled BEAM exports without loading candidate modules. It writes the selected release and entry to a private file so compiler output stays separate. Only a successful assembly in the temporary directory proceeds to the shared packer. [Mix task](crates/cli/src/build/assemble.exs) · [Packer](crates/cli/src/pack.rs)

Entry inference belongs to `build`. It checks the Elixir escript configuration, then a unique OTP callback, then a unique project module exporting `main/1`. An umbrella contributes only children present in the selected release. Use `--entry` or `--application` to resolve ambiguity. [Build integration tests](scripts/build.sh)

## Stock launcher

The packer locates the matching `tinfoil-launcher` beside its own executable and checks its versioned Mach-O or ELF marker. The launcher inherits standard streams, sets `TINFOIL_BIN_PATH` to the outer executable and uses Unix `exec` for handoff. Elixir CLI entries receive user arguments through `System.argv()` and can read the outer executable path with `System.fetch_env!("TINFOIL_BIN_PATH")`. The launcher sets `+B` for CLI entries to disable the interactive BREAK menu.

### Packaging and execution

1. Check the release's executable, bundled ERTS and launcher imports. [Resolve and stage native dependencies](#native-dependency-results) before archiving. Produce a sorted tar archive of regular files and directories, preserving executability, then compress it with Zstandard. Reject links and special files in this first implementation.
2. Work on a copy of the prebuilt launcher and check its format marker. On macOS, remove the old signature, attach the payload, update the Mach-O layout, apply an ad hoc signature and verify it with `codesign --verify --strict`. On Linux, append the payload directly. On both platforms, check the payload and atomically rename the finished executable into place.
3. On a BEAM command, locate the payload in the current executable, validate lengths, digest and metadata, then look up the digest in the cache. On macOS the default root is `~/Library/Caches/tinfoil-spike`. Linux uses the XDG cache directory. Both accept `TINFOIL_CACHE_DIR`.
4. On a miss, unpack into a private sibling directory. Reject escaping paths, check the release executable, and publish the complete directory by rename. Concurrent launches may duplicate extraction work, but they must converge on one complete tree. A warm launch reuses it. Invalid existing entries fail closed.
5. Run the release through its selected launch protocol. Mix eval disables distribution. The service protocols leave distribution to the release launcher. No network fetch or external decompressor is needed at runtime.

For thin arm64 Mach-O executables, the packer grows the final `__LINKEDIT` segment. Zero padding before the body aligns the following code signature to 16 bytes. The reader uses `LC_CODE_SIGNATURE.dataoff` to find the end of the trailer.

```text
launcher | padding | body | SHA-256(body) | u64le(body length) | TFOIL001 | signature
body = UTF-8 release name + LF + launch + LF + tar.zst bytes
launch = mix-eval:entry | mix-start:start | relx-foreground:foreground
entry = Module | otp:app | escript:app:Module
```

The inspector accepts earlier untagged Mix entries. New packages require a matching launcher that understands protocol tags. The digest covers the release and launch metadata. It excludes the launcher, so a new signature can reuse the same extracted tree. A checksum detects corruption. It provides no publisher identity. The spike trusts the local packager, launcher and cache owner, reads the bundle into memory, and does not rehash every extracted file on warm launch. A release may include a cookie or compiled configuration. Treat embedded files as public and supply secrets at runtime.

### Acceptance criteria

[The smoke test](scripts/smoke.sh) builds the tool once and packages the release with only system tools on PATH. It verifies the signature, re-signs a copy and runs it in an unrelated directory. The test checks argument boundaries, piped input and exit status 23. Two simultaneous cold launches must converge on one cache entry. A changed payload under the same release version must select a different entry. A wrong launcher, unsafe link or corrupt payload must fail.

## hexpm-mcp results

**Second spike · 9 December 2026.** The released [hexpm-mcp v0.3.10](https://github.com/joshrotenberg/hexpm-mcp/tree/v0.3.10) at `48fe80e` ran from one 11.89 MB file on Apple Silicon. The build used its existing plain Mix release with Elixir 1.20.5 and OTP 29. The staged release required native library relocation and an environment hook. Burrito remains a dependency of this tag. Its wrapper and runtime download service were never invoked.

### What broke

| Observed failure | Resolution in this spike | Where it belongs |
| --- | --- | --- |
| The first executable failed even on `--version` with `UndefinedFunctionError` for `HexpmMcp.CLI.main/1`. | Added `pack --application hexpm_mcp`. The release runs `Application.ensure_all_started(:hexpm_mcp, :permanent)` via `eval`, then waits with `Process.sleep(:infinity)`. | Shared runtime option for applications that own VM shutdown. It starts the requested dependency tree, without promising full OTP release boot semantics. |
| Plain Mix startup defaults to HTTP. The standalone installer could not find the outer executable. | The [Elixir entry module](examples/hexpm/entry.ex) supplies stdio and uses `TINFOIL_BIN_PATH` for `init --binary` unless explicitly supplied. It clears inherited Burrito markers so Cheer reads `System.argv()`. | Application-specific behavior. A future upstream integration could consume a documented launcher path directly. |
| The first Ctrl-C printed the Erlang BREAK menu to stdout and waited for another interrupt. | The launcher supplies `+B` so one SIGINT terminates the process by signal without corrupting stdout. SIGTERM and stdin EOF exit 0. | The stock launcher uses this behavior for all bundled CLIs. |
| `crypto.so` referenced Homebrew OpenSSL. After relocating libcrypto alone, a live request still loaded a Homebrew provider and another copy of libcrypto. | [The OpenSSL recipe](crates/native/src/macos/openssl.rs) adds the legacy provider, license and config to the Rust packer's dependency plan and sets the release environment. The shared repair code relocates both binaries. | Target-specific packaging. Checking link metadata alone misses runtime-loaded plugins. |

### Evidence and remaining risks

Both portability workflows use Mix’s `:tar` step to produce a platform-specific release archive from the tagged application. The build jobs pass the gzip file directly to `pack` using the default OTP entry. The runtime jobs download the resulting executable and launch it with `--transport stdio`. They check the MCP handshake, tool catalog and a live HTTPS lookup against Hex. The standalone CLI and installer checks use a separately assembled release with an additional Elixir entry module. [macOS workflow](.github/workflows/macos-portability.yml) · [Linux workflow](.github/workflows/linux-portability.yml)

[The integration test](scripts/hexpm.sh) checks that standalone repair and automatic staging give the same payload digest for the Elixir entry. It tests default OTP startup with explicit stdio and the Elixir entry with no arguments, explicit stdio and short flags. With isolated HOME and system-only PATH, [the client probe](scripts/check_hexpm.py) negotiated MCP 2025-11-25, checked all 24 tool names, exercised a tool validation error and a successful prompt, and verified stream cleanliness through shutdown. A SIGTERM notice stayed on stderr. CLI checks covered help, version, exit 2 on invalid transport and the outer executable path in an installation dry run.

With `HEXPM_LIVE=1`, a successful `info` lookup for Tinfoil triggered TLS. The running process mapped `beam.smp`, `crypto.so`, `libcrypto.4.dylib` and `legacy.dylib` from the extraction cache. The test checks for duplicate copies and Homebrew-loaded shared libraries. A separate `mcp-repl` session repeated the lookup after moving and renaming the executable into a path with spaces.

This establishes a working local stdio server on one development Mac. A clean Mac without Homebrew, Developer ID signing and notarization, other OpenSSL layouts, HTTP serving, and actual plugin installation remain untested. The shared OTP mode relies on the application to terminate the VM. Plain Mix releases that expect all release applications to start or rely on a specific boot order need a separate test.

## Native dependency results

**Third spike · 9 December 2026.** Keep dependency discovery in [`tinfoil-native`](crates/native/src/lib.rs). The same code handled OTP's crypto NIF, Exqlite and Rustler. Only OpenSSL needed extra knowledge about files loaded at runtime. The application-specific relocation script has been removed.

| Release | Inspection on macOS arm64 | Runtime evidence |
| --- | --- | --- |
| [hexpm-mcp 0.3.10](scripts/hexpm.sh) | 24 Mach-O images including two external binaries. Four edits covered `crypto.so`, `otp_test_engine.so`, `libcrypto.4.dylib` and `legacy.dylib`. | Direct packaging and packaging a repaired tree produced identical payloads. A live Hex request loaded one copy of each OpenSSL binary from the cache. Removing the provider failed verification. |
| [Exqlite 0.43.0](examples/exqlite) | The C NIF compiled with bundled SQLite. Its only import was `libSystem`. Its absolute install name was its own ID, so the plan normalized one ID and copied zero libraries. | An in-memory database returned two rows totaling 42. |
| [Rustler 0.38.0](examples/rustler) | The NIF imported a bridge by absolute path. The bridge used `@rpath` to import a second test library. The packer copied two libraries, edited all three images and removed the bridge's build-time search path. | Removing the leaf made source inspection fail. The packaged NIF returned 42 with both originals hidden. The test restored them afterward. |

[The NIF tests](scripts/native.sh) run renamed executables with a fresh cache, isolated home and system-only PATH. They rescan the extracted payloads. The Rustler case also checks the actual load commands with `otool`. The libraries in this fixture are deliberately small so the result depends on both calls.

### Packaging rules

1. Inspect regular files by magic and read arm64 load commands without executing input. Distinguish `LC_ID_DYLIB` from imports. Leave absolute system imports under `/usr/lib/` and `/System/Library/` alone. Follow other imports recursively, resolving absolute paths, `@loader_path` and unambiguous `@rpath` references against the importer's own run paths.
2. Preserve the release layout. Place external libraries in `native/` by canonical basename. Reject collisions and missing libraries. Require explicit `--allow` roots except for the narrow OTP build rule below. The launcher cannot rely on extracted files for its own load-time imports.
3. Apply edits only to a staged copy. Convert non-system imports to direct `@loader_path` references, normalize absolute IDs, remove run paths, ad hoc sign edited images and verify their signatures. Rescan the tree before publishing the repaired directory or archiving it.
4. For the supported Homebrew layout, require a matching legacy provider beside libcrypto and a license at the installation prefix. Include a minimal default configuration. Set `OPENSSL_MODULES` and default `OPENSSL_CONF` in Mix's staged `env.sh` or just after the release-root assignment in the staged extended Relx launchers. Both Relx launcher names are updated when present. These variables also reach child processes. For project builds only, the OTP crypto NIF can bring in exactly the versioned library, matching provider and license from the active `/opt/homebrew/opt/openssl@N` keg. The packer verifies the canonical paths against Homebrew’s Cellar. This exception never applies to a whole directory. The recipe recognizes versioned 3 and 4 libraries. The live Mix and Relx tests used OpenSSL 4.

### Limits

The scanner cannot infer arbitrary runtime loads or data files. Removing run paths may affect plugins loaded later. Add a targeted runtime test for any such library. The current implementation rejects embedded OpenSSL layouts it cannot verify, external frameworks, unresolved weak imports, inherited-only run paths and `@executable_path`. It inspects only the arm64 slice of universal binaries and refuses to edit those binaries. Thin them before repair. An image also needs enough header space for the new load commands. Verification checks dependencies and recipe files, without certifying the provenance, redistribution rights or runtime behavior of third-party libraries.

## Linux

The [ELF launcher](crates/runtime/src/elf.rs) carries a versioned marker section. The packer checks the architecture and marker, then appends the same body, digest, length and magic as on macOS. The Linux trailer ends at EOF. The ELF program headers are unchanged. Strip the launcher before packaging if needed. Stripping the finished bundle can discard its payload.

The [Linux backend](crates/native/src/linux.rs) reads ELF64 program headers and dynamic tags without running the binaries. It checks the ELF architecture and interpreter against the packaging target. A short list of system sonames, including the C and C++ runtimes and OpenSSL 3, stays on the host. `native inspect` lists these dependencies. Other imports must be bare sonames resolvable from the importing image’s own RPATH or RUNPATH. The scanner ignores the build host’s loader cache and `LD_LIBRARY_PATH`. It refuses missing libraries, conflicting resolutions and private replacements for system libraries.

External libraries are copied under their requested names into `native/` after canonical path checks against `--allow`. The packer uses `patchelf` to set a separate `$ORIGIN`-relative RUNPATH on each importer or remove unused build paths. It verifies the staged tree before packaging. [The Rustler fixture](scripts/native.sh) checks the NIF → bridge → leaf chain with `readelf`, hides both originals and runs the executable again. Exqlite builds SQLite into its NIF.

On Linux, `pack` and the Mix convenience command `build` accept `--strip-debug`. The ELF scanner selects only `erts-*/bin/beam.smp` with embedded debug sections. The packer runs GNU `strip --strip-debug` on a private copy before RUNPATH edits, restores permissions and verifies the staged release. [The fixture script](scripts/build-fixture.sh) builds a control and a stripped executable for each application on the same runner, checks the extracted section tables and compares their output and compressed sizes. Only the stripped executables go to the clean runtime job.

[The Linux workflow](.github/workflows/linux-portability.yml) targets Ubuntu 24.04 for both the build runner and a fresh runtime container. It checks a live Hex lookup and inspects `/proc/<pid>/maps` for the extracted ERTS and crypto NIF and the distro’s libcrypto. This workflow exercises the Ubuntu 24.04 glibc build. The inspector does not infer symbol version floors, inherited search paths or arbitrary runtime loads.

The musl build uses a statically linked launcher. During packaging, `patchelf` reserves interpreter space in the payload’s dynamic executables and the packer stages the Alpine loader alongside the other shared libraries. The launcher writes the final absolute interpreter path while extracting a private cache entry. Move the outer executable freely. If you change cache roots, allow the launcher to extract a fresh copy there.

## Windows

The launcher verifies the payload in a PE overlay and runs `erl.exe` with the Mix release’s clean boot files. It passes arguments directly to the VM and keeps the process tree in a Windows job object. The native inspector checks the architecture and imports of the packaged PE images. This workflow covers the stock Mix CLI entry and Windows x86-64.

## macOS deployment targets

Read the selected architecture’s slice of every release image and every external image in the copy plan. Use `LC_BUILD_VERSION.minos` for macOS or the older `LC_VERSION_MIN_MACOSX.version`. Ignore the SDK version. Compare major, minor and patch components numerically. For a bundle, include the actual launcher in that calculation. Report all ties, including libraries discovered indirectly. A non-macOS-only image fails inspection.

The maximum is a conservative lower bound for running the whole set of files. An optional helper can raise it even if the main program never invokes that helper. A missing declaration makes compatibility uncertain. `native verify --min-macos VERSION` and `pack --min-macos VERSION` require every image to declare a compatible target. The packer checks this before publishing an executable. Neither the Mach-O deployment targets nor the bundle format change.

On the development Mac, the launcher alone declared 11.0. The hexpm-mcp payload required 27.0 because of ERTS and OpenSSL. Exqlite and Rustler both required 27.2, set by `sqlite3_nif.so` and the two external fixture libraries respectively. The [workflow](.github/workflows/macos-portability.yml) builds its own artifacts on macOS 26 and checks the actual versions against an explicit 26.0 baseline. The fixture build sets `MACOSX_DEPLOYMENT_TARGET` to match. ERTS and OpenSSL come from Homebrew bottles and keep their original targets. The [runtime job](scripts/portable.sh) then exercises those artifacts on a separate runner with Homebrew access blocked.

## Prebuilt tools and the first consumer

**15 December 2026.** The [tool build](https://github.com/joshrotenberg/tinfoil-spike/actions/runs/49725084321) produced five tarballs of 1.08–1.42 MB. Each contains the CLI and launcher built together for one target. The [hexpm-mcp rehearsal](https://github.com/joshrotenberg/hexpm-mcp/actions/runs/49725386564) downloaded each pair by run ID and target, checked a SHA-256 pinned in the consumer, and packed an ordinary Mix tarball. The consumer needed no Rust compilation. [Installation instructions](SPIKE.md#try-a-prebuilt-tool-pair)

| README promise | Evidence | Remaining work |
| --- | --- | --- |
| Install the packager once per target | The downloaded pair worked on Apple Silicon, Intel macOS, both Linux musl architectures and Windows x86-64. The [v0.1.0-rc.1 prerelease](https://github.com/joshrotenberg/tinfoil-spike/releases/tag/v0.1.0-rc.1) gives those five targets versioned download URLs and SHA-256 checksums. | Add release provenance. The glibc packer still requires a source build. |
| Give users a runnable file | Each executable served 24 MCP tools and completed a live HTTPS lookup. Both Linux architectures ran on Alpine and Ubuntu. Both macOS builds declared a 14.0 minimum and ran on macOS 15 with Homebrew blocked. | Run on macOS 14 itself and test a signed, notarized download under quarantine. |
| Keep existing installers | The shell and PowerShell installers verified the archives and replaced a placeholder executable in CI. On Apple Silicon, the shell installer also upgraded a real Burrito 0.3.10 installation to the 0.3.11 candidate and rolled back. Switching between both 0.3.11 builds worked in the same install directory. | Exercise the published download and upgrade path when a release is authorized. The rehearsal used local copies of the assets. |

Combining the five checksums exposed a Windows CRLF terminator that Unix `shasum` read as part of the filename. The [cutover PR](https://github.com/joshrotenberg/hexpm-mcp/pull/108) now writes LF on every target and verifies the combined manifest in a read-only job before publication.

The Windows ZIP contained 19 ERTS debug symbol files. A [Windows-only experiment](https://github.com/joshrotenberg/hexpm-mcp/actions/runs/49726153144) moved `erts-*/bin/*.pdb` out of a staged copy and packed it again. The executable fell from 39,209,517 to 16,707,828 bytes and passed the same runtime and installer tests. The resulting ZIP was 16.1 MB. The experiment used the stock packer. A Windows equivalent of Linux's `--strip-debug` could make this a packaging option.

## Work after the spike

1. **Verify portability.** Repeat the hexpm-mcp live test on a clean Mac without Homebrew. Exercise target-specific shared libraries, runtime configuration and NIFs on that machine. Validate signed downloads under quarantine before promising macOS distribution.
2. **Harden the packager.** Define compatibility checks, bounded extraction, cache ownership, cleanup and a signing policy before using untrusted artifacts.
3. **Add targets one at a time.** Build on matching native CI runners. Verify the ERTS, ABI and native libraries on each target. Treat Windows process behavior, PE signing, glibc compatibility and macOS notarization as separate engineering tasks. Defer hosted ERTS downloads and cross-compilation.
4. **Integrate with existing distribution workflows.** Pass the executable from `pack` to Tinfoil’s publishing and installer pipeline. Exercise the migration gate above before switching existing users. Publishing requires a separate explicit action.

Standalone `.exs` scripts, `Mix.install`, project-root build adapters for other BEAM tools, remote clients and a generic daemon protocol are future experiments. None is required to validate the first release workflow.
