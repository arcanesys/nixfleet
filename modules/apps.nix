{...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    isLinux = builtins.elem system ["x86_64-linux" "aarch64-linux"];
    mkScript = name: description: text: {
      type = "app";
      program = "${pkgs.writeShellScriptBin name text}/bin/${name}";
      meta.description = description;
    };
  in {
    apps = {
      "validate" = mkScript "validate" "Single entry point for the whole test suite (format + eval + hosts + VM + Rust + clippy)" ''
        set -uo pipefail

        # Propagate Ctrl+C to all child processes (nix build, cargo, etc.)
        trap 'kill 0; exit 130' INT TERM

        GREEN='\033[1;32m'
        RED='\033[1;31m'
        YELLOW='\033[1;33m'
        NC='\033[0m'

        PASS=0
        FAIL=0
        SKIP=0
        FAST=0
        VM=0
        RUST=0

        # Default: fast mode (format + eval + host builds). Flags add tiers.
        #
        #   (none)    fast: format + flake check + eval-* + host builds
        #   --vm      + every vm-* check (slow - minutes per check)
        #   --rust    + cargo test --workspace + cargo clippy --workspace
        #             + nix build of each rust package (runs test suite
        #               under the nix build sandbox, catches
        #               environment-dependent test failures that dev-shell
        #               cargo test misses)
        #   --all     everything
        #
        # --all is the intended single entry point for "test everything"
        # (CI, pre-merge, pre-release). Don't list individual nix build /
        # cargo commands in docs - point at this script.
        while [[ ''${#} -gt 0 ]]; do
          case "''${1}" in
            --fast) FAST=1; shift ;;
            --vm) VM=1; shift ;;
            --rust) RUST=1; shift ;;
            --all) VM=1; RUST=1; shift ;;
            *) echo "Unknown option: ''${1}"; exit 1 ;;
          esac
        done

        check() {
          local name="$1"
          shift
          printf "%-48s" "$name"
          if OUTPUT=$("$@" 2>&1); then
            echo -e "''${GREEN}OK''${NC}"
            PASS=$((PASS + 1))
          else
            echo -e "''${RED}FAIL''${NC}"
            # Strip nix evaluation warnings from error output
            echo "$OUTPUT" | grep -v '^evaluation warning:' | grep -v '^[[:space:]]\{20,\}' | tail -10
            FAIL=$((FAIL + 1))
          fi
        }

        # Schedule every derivation in a batch in ONE `nix build`
        # invocation so nix can parallelise independent builds across
        # CPU cores. Per-target PASS/FAIL reporting then re-runs
        # `nix build` on each one individually - those calls are
        # sub-second cache hits against the already-realised store
        # paths, but keep the granular line-per-target output.
        #
        # `--keep-going` lets independent targets keep building after
        # one fails, so a single broken host does not block the rest
        # and the final summary lists every real failure.
        #
        # Arguments: a space-separated list of installable strings
        # (everything that would go after `nix build`).
        prebuild_parallel() {
          # Build all targets in one invocation so nix can parallelise.
          # stderr is discarded to suppress evaluation warnings
          # (impermanence UID/GID noise from test hosts). Failures are
          # tolerated - the per-target `check` calls give PASS/FAIL.
          nix build --no-link --keep-going "$@" >/dev/null 2>&1 || true
        }

        # Order: fastest/most-likely-to-fail first.
        # 1. Format    (~2s)  - style issues
        # 2. Flake     (~5s)  - eval errors across all outputs
        # 3. Eval      (~5s)  - module logic
        # 4. Rust test (~15s) - code bugs (fast with nextest + merged binaries)
        # 5. Rust lint  (~5s) - warnings/style
        # 6. Hosts    (~30s+) - NixOS config errors
        # 7. Packages  (~1m)  - sandbox-specific failures
        # 8. VM tests (min+)  - full integration, slowest

        echo "=== Formatting ==="
        check "nix fmt" nix fmt -- --fail-on-change

        echo ""
        echo "=== Flake Check (eval-only) ==="
        # `--no-eval-cache` defends against the runner's eval-cache holding
        # stale store-path references after the daemon GCs a `.drv` the
        # cache still points at. Cheap: a few seconds of fresh eval per
        # run vs. a hard-to-reproduce CI failure on every cache eviction.
        check "nix flake check --no-build" nix flake check --no-build --no-eval-cache --quiet

        echo ""
        echo "=== Eval Tests ==="
        ${
          if isLinux
          then ''
            # Per-host eval-* checks were removed during the framework
            # decoupling (defined against an example fleet that no
            # longer ships). The mkFleet-eval-tests check exercises
            # the lib-level harness with every fixture under
            # tests/lib/mk-fleet/.
            check "mkFleet-eval-tests" nix build ".#checks.${system}.mkFleet-eval-tests" --no-link --quiet
          ''
          else ''
            echo -e "''${YELLOW}SKIP (Linux-only checks)''${NC}"
            SKIP=$((SKIP + 1))
          ''
        }

        if [ "$RUST" = "1" ]; then
          echo ""
          echo "=== Rust Tests ==="
          check "cargo nextest run" \
            nix develop --command cargo nextest run --workspace

          echo ""
          echo "=== Rust Lint ==="
          check "cargo clippy --workspace -D warnings" \
            nix develop --command cargo clippy --workspace --all-targets -- -D warnings

          echo ""
          echo "=== Pure-crate dependency contract (RFC-0006 §11) ==="
          # The pure crates MUST NOT pull tokio / reqwest / rusqlite /
          # hyper. The boundary is the safety contract of the
          # functional-core architecture (RFC-0006 §3 + §8). A
          # transitive leak — a new helper crate that brings tokio
          # in, a feature flag that activates rusqlite — would silently
          # bring I/O surface into the reducer's compilation unit and
          # is exactly the disease the v0.2 fold is designed to prevent.
          # This guard is the mechanical enforcement; force-test by
          # adding tokio to nixfleet-state-machine/Cargo.toml in a
          # throwaway commit and verifying the guard fails red.
          check "purity: nixfleet-state-machine" \
            nix develop --command bash -c '
              set -euo pipefail
              if cargo tree -p nixfleet-state-machine --depth=20 \
                   | grep -E "^[│ ├└─]*\b(tokio|reqwest|rusqlite|hyper)\b"; then
                echo "FORBIDDEN dependency in nixfleet-state-machine"
                exit 1
              fi
            '
          check "purity: nixfleet-reconciler" \
            nix develop --command bash -c '
              set -euo pipefail
              if cargo tree -p nixfleet-reconciler --depth=20 \
                   | grep -E "^[│ ├└─]*\b(tokio|reqwest|rusqlite|hyper)\b"; then
                echo "FORBIDDEN dependency in nixfleet-reconciler"
                exit 1
              fi
            '

          echo ""
          echo "=== Fresh-checkout build sanity ==="
          # Phase 7h caught an untracked load-bearing module
          # (runtime/wire.rs) that built locally but would fail any
          # clean checkout. This guard runs `cargo clean && cargo
          # check` in a fresh build tree — any file missing from git
          # tracking but referenced by `mod ...` declarations surfaces
          # as a compile error. Cheap; runs after the other guards
          # because clean wipes their build artifacts.
          check "fresh-checkout cargo check" \
            nix develop --command bash -c '
              set -euo pipefail
              cargo clean
              cargo check --workspace --all-targets
            '
        fi

        echo ""
        echo "=== NixOS Host Builds ==="
        HOSTS=$(nix eval .#nixosConfigurations --apply 'x: builtins.concatStringsSep " " (builtins.attrNames x)' --raw 2>/dev/null)
        HOST_ATTRS=""
        for host in $HOSTS; do
          HOST_ATTRS="$HOST_ATTRS .#nixosConfigurations.$host.config.system.build.toplevel"
        done
        prebuild_parallel $HOST_ATTRS
        for host in $HOSTS; do
          check "$host" nix build ".#nixosConfigurations.$host.config.system.build.toplevel" --no-link --quiet
        done

        ${
          if isLinux
          then ''
            if [ "$RUST" = "1" ]; then
              echo ""
              echo "=== Rust Package Builds (nix sandbox) ==="
              prebuild_parallel \
                .#checks.${system}.workspace-tests \
                .#packages.${system}.nixfleet-agent \
                .#packages.${system}.nixfleet-control-plane \
                .#packages.${system}.nixfleet-cli \
                .#packages.${system}.oci-nixfleet \
                .#checks.${system}.oci-image-config
              check "workspace-tests" nix build ".#checks.${system}.workspace-tests" --no-link
              for pkg in nixfleet-agent nixfleet-control-plane nixfleet-cli; do
                check "package: $pkg" \
                  nix build ".#packages.${system}.$pkg" --no-link
              done

              # The OCI image layers over the crane packages above, so it
              # belongs in this tier rather than the fast one. dockerTools
              # is a plain derivation - no daemon, no network, no
              # privileged ops - so it builds in the nix sandbox.
              check "package: oci-nixfleet" \
                nix build ".#packages.${system}.oci-nixfleet" --no-link
              check "oci-image-config" \
                nix build ".#checks.${system}.oci-image-config" --no-link
            fi

            if [ "$VM" = "1" ]; then
              echo ""
              echo "=== Harness Integration Tests ==="
              # Match every `fleet-harness-*` flake check - pure-runCommand
              # auditor scenarios (auditor-chain, corruption-rejection,
              # manifest-tamper-rejection) and microvm-based scenarios
              # (smoke, teardown, signed-roundtrip, secret-hygiene,
              # boot-recovery, module-rollouts-wire, rollback-policy,
              # fleet-N).
              # The previous `vm-.*` regex matched zero scenarios.
              VM_TESTS=$(nix eval ".#checks.${system}" \
                  --apply 'cs: builtins.concatStringsSep " " (builtins.filter (n: builtins.match "fleet-harness-.*" n != null) (builtins.attrNames cs))' \
                  --raw 2>/dev/null)
              VM_ATTRS=""
              for t in $VM_TESTS; do
                VM_ATTRS="$VM_ATTRS .#checks.${system}.$t"
              done
              prebuild_parallel $VM_ATTRS
              for t in $VM_TESTS; do
                check "$t" nix build ".#checks.${system}.$t" --no-link --quiet
              done
            fi
          ''
          else ""
        }

        echo ""
        echo "==================================="
        echo -e "''${GREEN}Passed: $PASS''${NC}  ''${RED}Failed: $FAIL''${NC}  ''${YELLOW}Skipped: $SKIP''${NC}"
        if [ "$FAIL" -gt 0 ]; then exit 1; fi
      '';

      "docs" = mkScript "docs" "Build the mdbook documentation at docs/mdbook/book/" ''
        set -euo pipefail
        cd "$(git rev-parse --show-toplevel)"
        ${pkgs.mdbook}/bin/mdbook build docs/mdbook
        echo "Book built at docs/mdbook/book/index.html"
      '';

      "docs-serve" = mkScript "docs-serve" "Serve the mdbook documentation locally" ''
        set -euo pipefail
        cd "$(git rev-parse --show-toplevel)"
        ${pkgs.mdbook}/bin/mdbook serve --open docs/mdbook
      '';
    };
  };
}
