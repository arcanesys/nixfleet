# Container images

NixFleet ships a single OCI image, `nixfleet`, so the control plane can run on a container runtime that is not a Nix host - Kubernetes, ECS, plain Docker or Podman. The image carries the control-plane server and the operator CLI; the workload picks a binary with `command:`.

The image is self-contained. Everything the binaries need, including glibc and the CA bundle, is baked in - the host needs no Nix, no `/nix/store`, and no NixOS.

## Licensing - read before you publish

The control plane is [AGPL-3.0](https://github.com/arcanesys/nixfleet/blob/main/LICENSE-AGPL); the CLI and the rest of the framework are MIT. Because both binaries ship in one image, **the published image is AGPL-3.0 as a distributed whole**, and whoever pushes it carries the AGPL §13 source-offer obligation to anyone who can reach the running service.

The image is labelled accordingly:

```
org.opencontainers.image.licenses = AGPL-3.0-only
org.opencontainers.image.source   = https://github.com/arcanesys/nixfleet
```

The `source` label is part of satisfying that obligation. If you fork and modify the control plane, point it at your fork.

## Build and load

```sh
nix build .#oci-nixfleet
docker load < result          # or: podman load < result
```

`result` is a real gzipped tarball, so `docker load`, `podman load` and `skopeo copy docker-archive:result` all work directly.

## Run the service

```sh
docker run --rm -p 8080:8080 \
  -e NIXFLEET_CP_TLS_CERT=/tls/tls.crt \
  -e NIXFLEET_CP_TLS_KEY=/tls/tls.key \
  -e NIXFLEET_CP_ARTIFACT=/cfg/fleet.resolved.json \
  -e NIXFLEET_CP_SIGNATURE=/cfg/fleet.resolved.sig \
  -e NIXFLEET_CP_OBSERVED=/cfg/observed.json \
  -e NIXFLEET_CP_TRUST_FILE=/cfg/trust.json \
  -v "$PWD/tls:/tls:ro" \
  -v "$PWD/cfg:/cfg:ro" \
  -v nixfleet-cp-data:/var/lib/nixfleet-cp \
  nixfleet:latest
```

The default command is `nixfleet-control-plane serve`, so a bare `docker run` starts the service.

## Run the CLI from the same image

```sh
docker run --rm nixfleet:latest nixfleet status --control-plane https://cp.example:8080
```

Operators normally run `nixfleet` from their own machine against the control-plane endpoint; the in-image CLI is for CI jobs and ops pods.

## Image contract

| Property | Value |
|---|---|
| Entrypoint | *(empty - so `command:` arrays work verbatim)* |
| Default command | `nixfleet-control-plane serve` |
| Binaries on `PATH` | `/bin/nixfleet-control-plane`, `/bin/nixfleet` |
| User | `65534:65534` (numeric, for OpenShift / restricted Pod Security) |
| Exposed port | `8080/tcp` |
| State volume | `/var/lib/nixfleet-cp` |
| Shell | none - the image is deliberately minimal |

Because there is no shell, `docker exec … sh` and `kubectl exec -it … -- sh` give you nothing. Use `kubectl debug` with a separate tooling image.

## Configuration

Every control-plane flag has a matching `NIXFLEET_CP_*` environment variable; an explicit flag still wins. The image presets two of them:

| Variable | Image default |
|---|---|
| `NIXFLEET_CP_LISTEN` | `0.0.0.0:8080` |
| `NIXFLEET_CP_DB_PATH` | `/var/lib/nixfleet-cp/cp.db` |

These have no default and must be supplied:

| Variable | What it points at |
|---|---|
| `NIXFLEET_CP_TLS_CERT` / `NIXFLEET_CP_TLS_KEY` | server TLS keypair |
| `NIXFLEET_CP_ARTIFACT` / `NIXFLEET_CP_SIGNATURE` | signed `fleet.resolved.json` and its signature |
| `NIXFLEET_CP_OBSERVED` | observed-state projection |

`NIXFLEET_CP_TRUST_FILE` defaults to `/etc/nixfleet/cp/trust.json`; set it if you mount the trust roots elsewhere. `NIXFLEET_CP_CLIENT_CA` enables required mTLS. Run `nixfleet-control-plane serve --help` in the image for the full surface.

## Kubernetes

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nixfleet-control-plane
spec:
  replicas: 1
  selector:
    matchLabels: { app: nixfleet-control-plane }
  template:
    metadata:
      labels: { app: nixfleet-control-plane }
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        fsGroup: 65534
      containers:
        - name: control-plane
          image: ghcr.io/arcanesys/nixfleet:v0.2.0
          command: ["nixfleet-control-plane", "serve"]
          ports:
            - containerPort: 8080
          env:
            - { name: NIXFLEET_CP_TLS_CERT, value: /tls/tls.crt }
            - { name: NIXFLEET_CP_TLS_KEY,  value: /tls/tls.key }
            - { name: NIXFLEET_CP_ARTIFACT, value: /cfg/fleet.resolved.json }
            - { name: NIXFLEET_CP_SIGNATURE, value: /cfg/fleet.resolved.sig }
            - { name: NIXFLEET_CP_OBSERVED, value: /cfg/observed.json }
            - { name: NIXFLEET_CP_TRUST_FILE, value: /cfg/trust.json }
          volumeMounts:
            - { name: tls,  mountPath: /tls, readOnly: true }
            - { name: cfg,  mountPath: /cfg, readOnly: true }
            - { name: data, mountPath: /var/lib/nixfleet-cp }
      volumes:
        - { name: tls,  secret: { secretName: nixfleet-cp-tls } }
        - { name: cfg,  configMap: { name: nixfleet-cp-config } }
        - { name: data, persistentVolumeClaim: { claimName: nixfleet-cp-data } }
```

A one-shot CLI job uses the same image with a different `command:`:

```yaml
command: ["nixfleet", "status", "--control-plane", "https://nixfleet-control-plane:8080"]
```

`fsGroup` matters: the control plane writes its SQLite database into `/var/lib/nixfleet-cp` as uid 65534, so the mounted volume must be group-writable by it.

## Publishing a multi-arch tag

```sh
nix run .#oci-push -- ghcr.io/arcanesys/nixfleet:v0.2.0
```

This builds the image for `x86_64-linux` and `aarch64-linux`, pushes each as `<tag>-amd64` / `<tag>-arm64`, and publishes a manifest list at `<tag>`.

**Prerequisite:** building the non-native architecture needs either binfmt emulation on the builder (`boot.binfmt.emulatedSystems = [ "aarch64-linux" ]`) or a remote builder for that system. This repo's CI has neither, so `oci-push` is a manual release step today. The script checks up front and tells you which builder is missing rather than failing deep inside a Nix build.

## What is not shipped, and why

- **No agent image.** The agent activates closures on the host it manages - it drives `systemd-run` and `switch-to-configuration` against `/run/current-system`, and derives its host identity partly from `/proc/sys/kernel/random/boot_id`, which every container on a host shares. A containerised agent could not do its job, and two of them would report the same identity. Run the agent as a NixOS (or nix-darwin) service on the host it manages.
- **No separate auditor image.** `nixfleet-verify-artifact` and `nixfleet-canonicalize` are kept on deliberately lean closures so a third-party auditor can verify signed artefacts without pulling the operator network stack. Folding them into this image would defeat that. Run them via `nix run .#nixfleet-verify-artifact`, or ask for a dedicated lean image.
- **Operator minting tooling is present.** The bundled `nixfleet` CLI includes `mint-token` and `mint-operator-cert`. The control plane holds no signing keys by design, so the blast radius is bounded, but the binaries do sit inside the network-exposed pod. If that is unacceptable in your threat model, build a control-plane-only image from `modules/oci-images.nix` by dropping `nixfleet-cli` from `imageContents`.

## What CI verifies, and what it does not

`nix run .#validate -- --rust` builds the image in the Nix sandbox and runs the `oci-image-config` check, which asserts the numeric user, the default command, `SSL_CERT_FILE` and `PATH`, the exposed port, the AGPL labels, that both binaries are on `PATH`, and that no shell crept in.

Not covered automatically, and worth testing yourself before you rely on it:

- the manifest-list push (needs a registry and network)
- execution of the `arm64` image (the sandbox has no emulation)
- behaviour on non-NixOS runtimes - Docker Desktop, OpenShift, ECS
- long-run behaviour: database growth, restart policy, graceful shutdown

The single most important thing to confirm by hand is that an HTTPS artefact poll succeeds from inside the container. That exercises the `cacert` + `SSL_CERT_FILE` wiring, which is the detail most likely to be wrong in a scratch image.
