# `nix run .#oci-push -- <registry/repo:tag>` - publish the nixfleet image
# for both Linux architectures behind one multi-arch manifest list.
#
# FOOTGUN: building the non-native image needs emulation or a remote
# builder. Neither exists in this repo's CI today, so the script checks
# up front and says exactly that rather than letting Nix fail obscurely
# several minutes in.
#
# skopeo and buildah are both daemonless, which is what makes this usable
# from a CI runner with no container runtime installed. The image is a
# real tarball (buildLayeredImage, not streamLayeredImage) precisely
# because `skopeo copy docker-archive:` needs a seekable file.
{...}: {
  perSystem = {
    pkgs,
    lib,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      apps.oci-push = {
        type = "app";
        meta.description = "Push the nixfleet OCI image for both Linux arches behind one manifest list";
        program = "${pkgs.writeShellScriptBin "oci-push" ''
          set -euo pipefail

          export PATH="${lib.makeBinPath [pkgs.skopeo pkgs.buildah pkgs.nix pkgs.coreutils]}:$PATH"

          if [ "$#" -ne 1 ]; then
            echo "usage: nix run .#oci-push -- <registry>/<repo>:<tag>" >&2
            echo "example: nix run .#oci-push -- ghcr.io/arcanesys/nixfleet:v0.2.0" >&2
            exit 2
          fi
          REF="$1"

          # Arch suffixes follow the OCI GOARCH names the manifest uses.
          declare -A ARCH=( [x86_64-linux]=amd64 [aarch64-linux]=arm64 )

          # Fail fast and specifically on the missing-builder case.
          #
          # FOOTGUN: `nix build --dry-run` is NOT a buildability test - it
          # only evaluates, and happily reports a full plan for a foreign
          # system it cannot actually build. Ask Nix what it can target
          # instead: the native system, anything in `extra-platforms`
          # (what boot.binfmt.emulatedSystems populates), or a system
          # named by a configured remote builder.
          HOST_SYSTEM="$(nix config show system 2>/dev/null || echo "${system}")"
          EXTRA_PLATFORMS="$(nix config show extra-platforms 2>/dev/null || true)"
          BUILDERS="$(nix config show builders 2>/dev/null || true)"

          can_build() {
            local sys="$1"
            [ "$sys" = "$HOST_SYSTEM" ] && return 0
            printf '%s\n' $EXTRA_PLATFORMS | grep -qx "$sys" && return 0
            printf '%s' "$BUILDERS" | grep -q "$sys" && return 0
            return 1
          }

          for sys in "''${!ARCH[@]}"; do
            if ! can_build "$sys"; then
              echo "oci-push: cannot build $sys on $HOST_SYSTEM." >&2
              echo "Configure binfmt emulation (boot.binfmt.emulatedSystems = [ \"$sys\" ])" >&2
              echo "or a remote builder for $sys, then re-run." >&2
              exit 1
            fi
          done

          buildah manifest rm "$REF" >/dev/null 2>&1 || true
          buildah manifest create "$REF"

          for sys in "''${!ARCH[@]}"; do
            arch="''${ARCH[$sys]}"
            echo "==> building $sys image"
            out="$(nix build --no-link --print-out-paths ".#packages.$sys.oci-nixfleet")"

            echo "==> pushing $REF-$arch"
            skopeo copy "docker-archive:$out" "docker://$REF-$arch"

            buildah manifest add "$REF" "docker://$REF-$arch"
          done

          echo "==> pushing manifest list $REF"
          buildah manifest push --all "$REF" "docker://$REF"
          echo "pushed $REF (amd64 + arm64)"
        ''}/bin/oci-push";
      };
    };
}
