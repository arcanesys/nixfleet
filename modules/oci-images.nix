# OCI image for running nixfleet on a container runtime that is not a Nix
# host (Kubernetes, ECS, plain Docker). Internal flake plumbing, so it
# lives at `modules/` root rather than in a layer subdirectory
# (docs/design/source-layout.md).
#
# ONE image carries both the control-plane server and the operator CLI;
# the workload picks a binary with `command:`. Consequences of that
# choice, recorded on purpose:
#
#   - The control plane is AGPL (LICENSE-AGPL) and the CLI is MIT, so the
#     combined image is AGPL-3.0 as a distributed whole. Labelled as such;
#     whoever publishes it carries the section 13 source-offer obligation.
#   - `nixfleet` includes `mint-token` / `mint-operator-cert`, so operator
#     minting tooling ships inside the network-exposed pod. The control
#     plane holds no signing keys by design, which bounds the blast
#     radius, but the binaries are present.
#
# NON-GOAL: an agent image. The agent activates closures on the host it
# manages (systemd-run + switch-to-configuration against
# /run/current-system), so a containerised agent cannot do its job.
{...}: {
  perSystem = {
    pkgs,
    lib,
    config,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) (
      let
        # LOADBEARING: cacert here AND SSL_CERT_FILE in the image config
        # below. reqwest is built with rustls-tls-native-roots
        # (Cargo.toml), which reads the SYSTEM trust store - a scratch
        # image has none, so every HTTPS artefact poll (channel-refs,
        # revocations, bootstrap-nonces) fails TLS unless both halves are
        # present.
        #
        # `contents` symlink-joins each package at the image root, so both
        # binaries land in /bin. That is what makes a bare
        # `command: ["nixfleet-control-plane", "serve"]` resolve.
        #
        # Shared with the oci-image-config check below so the two can
        # never drift apart.
        imageContents = [
          config.packages.nixfleet-control-plane
          config.packages.nixfleet-cli
          pkgs.cacert
          pkgs.dockerTools.fakeNss
        ];

        image = pkgs.dockerTools.buildLayeredImage {
          name = "nixfleet";
          tag = "latest";
          contents = imageContents;

          # Pre-create the state dir owned by the runtime uid so the image
          # works without a mounted volume. fakechroot is what allows
          # chown inside the layer.
          enableFakechroot = true;
          fakeRootCommands = ''
            mkdir -p /var/lib/nixfleet-cp
            chown 65534:65534 /var/lib/nixfleet-cp
          '';

          config = {
            # Empty on purpose: Kubernetes `command:` replaces Entrypoint,
            # so leaving it empty makes the documented command: arrays
            # work verbatim for both the server and the CLI workload.
            Entrypoint = [];
            Cmd = ["nixfleet-control-plane" "serve"];
            Env = [
              "PATH=/bin"
              "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "NIXFLEET_CP_LISTEN=0.0.0.0:8080"
              "NIXFLEET_CP_DB_PATH=/var/lib/nixfleet-cp/cp.db"
            ];
            # FOOTGUN: numeric, never a name. OpenShift and restricted Pod
            # Security reject images whose USER is a name and will not
            # resolve it against /etc/passwd.
            User = "65534:65534";
            ExposedPorts."8080/tcp" = {};
            Volumes."/var/lib/nixfleet-cp" = {};
            Labels = {
              "org.opencontainers.image.title" = "nixfleet";
              "org.opencontainers.image.description" = "NixFleet control plane and operator CLI";
              # Stricter of the two licences governs the combined image.
              "org.opencontainers.image.licenses" = "AGPL-3.0-only";
              "org.opencontainers.image.source" = "https://github.com/arcanesys/nixfleet";
            };
          };
        };

        # The symlink-joined root, i.e. exactly what lands at / in the
        # image. Asserting against this is what proves the binaries are on
        # PATH and that no shell crept in via a transitive contents entry.
        imageRoot = pkgs.symlinkJoin {
          name = "oci-nixfleet-root";
          paths = imageContents;
        };
      in {
        packages.oci-nixfleet = image;

        # Pure check over the RENDERED image config (image.stream.conf is
        # the final config JSON dockerTools hands the runtime) plus the
        # joined root. Catches the posture regressions that are silent at
        # eval time: a named USER, a dropped SSL_CERT_FILE, a shell
        # arriving in the closure.
        checks.oci-image-config =
          pkgs.runCommand "oci-image-config" {
            nativeBuildInputs = [pkgs.jq];
          } ''
            set -euo pipefail
            conf=${image.stream.conf}

            jq -e '.config.User == "65534:65534"' "$conf" > /dev/null \
              || { echo "FAIL: image User must be numeric 65534:65534" >&2; exit 1; }

            jq -e '.config.Cmd == ["nixfleet-control-plane", "serve"]' "$conf" > /dev/null \
              || { echo "FAIL: default Cmd is not the control-plane serve invocation" >&2; exit 1; }

            # LOADBEARING: without SSL_CERT_FILE, rustls-native-certs finds
            # no trust store and every HTTPS artefact poll fails.
            jq -e '[.config.Env[] | select(startswith("SSL_CERT_FILE="))] | length == 1' "$conf" > /dev/null \
              || { echo "FAIL: SSL_CERT_FILE missing from image Env" >&2; exit 1; }
            jq -e '[.config.Env[] | select(. == "PATH=/bin")] | length == 1' "$conf" > /dev/null \
              || { echo "FAIL: PATH=/bin missing - bare command: names would not resolve" >&2; exit 1; }

            jq -e '.config.ExposedPorts | has("8080/tcp")' "$conf" > /dev/null \
              || { echo "FAIL: port 8080/tcp not exposed" >&2; exit 1; }
            jq -e '.config.Labels["org.opencontainers.image.licenses"] == "AGPL-3.0-only"' "$conf" > /dev/null \
              || { echo "FAIL: combined image must be labelled AGPL-3.0-only" >&2; exit 1; }
            jq -e '.config.Labels["org.opencontainers.image.source"] | length > 0' "$conf" > /dev/null \
              || { echo "FAIL: image.source label is required for the AGPL source offer" >&2; exit 1; }

            test -x ${imageRoot}/bin/nixfleet-control-plane \
              || { echo "FAIL: /bin/nixfleet-control-plane missing from image root" >&2; exit 1; }
            test -x ${imageRoot}/bin/nixfleet \
              || { echo "FAIL: /bin/nixfleet missing from image root" >&2; exit 1; }

            # The image is deliberately shell-free; a shell appearing here
            # means something pulled one in transitively.
            if [ -e ${imageRoot}/bin/sh ]; then
              echo "FAIL: /bin/sh present - the image is meant to be minimal" >&2
              exit 1
            fi

            echo "PASS: oci-nixfleet image config and root layout"
            touch $out
          '';
      }
    );
}
