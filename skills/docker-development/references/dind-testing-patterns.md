<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Docker-in-Docker (DinD) Testing Patterns

Patterns for running Docker inside Docker in CI environments (Molecule, Testcontainers, nested builds).

## The Overlay-on-Overlay Problem

GitHub Actions runners (and most CI platforms) use the `overlay2` filesystem driver for Docker. When you run Docker inside Docker (e.g., Molecule testing Ansible roles, Testcontainers, nested builds), the inner Docker daemon also tries to use `overlay2`. The Linux kernel **cannot stack overlay-on-overlay** — this fails with:

```
mount source: "overlay", fstype: overlay, err: invalid argument
```

This affects any CI job that starts Docker containers from within a Docker container.

## Solution: overlay2 on a Volume

Give the **inner** Docker daemon a volume for `/var/lib/docker` and set `overlay2`. The volume lies on the file system of the host, so there is no overlay below it. Both parts are needed:

- Without the volume the daemon does not start with `overlay2`.
- Without `overlay2` a fresh Docker 29 uses the containerd image store. Its data goes to `/var/lib/containerd`, which is outside the volume, and the first `docker run` fails.

### Molecule + geerlingguy.docker Role

Docker in the instance needs systemd, so start from the platform in [Systemd in Containers](#systemd-in-containers) and add the volume:

```yaml
# molecule/default/molecule.yml
driver:
  name: docker
platforms:
  - name: instance
    # image, command, privileged, cgroupns_mode and tmpfs as in "Systemd in Containers"
    keep_volumes: false
    volumes:
      - /var/lib/docker
      - /sys/fs/cgroup:/sys/fs/cgroup:rw
```

```yaml
# molecule/default/prepare.yml
- name: Prepare
  hosts: all
  pre_tasks:
    - name: Load the package lists, which the image does not have
      ansible.builtin.apt:
        update_cache: true
      when: ansible_facts['os_family'] == 'Debian'
  tasks:
    - name: Install Docker with overlay2
      ansible.builtin.include_role:
        name: geerlingguy.docker
      vars:
        docker_daemon_options:
          storage-driver: overlay2
```

`keep_volumes: false` removes the volume together with the instance. Molecule keeps it by default. In a CI job with a `docker:dind` service the volume lies inside the volume of that service. GitLab Runner removes that one with the job. A self-hosted GitHub Actions runner removes the service without its volume, so there each job leaves it behind.

### In an Image for Test Hosts

```dockerfile
COPY daemon.json /etc/docker/daemon.json
VOLUME /var/lib/docker
```

```json
{
  "storage-driver": "overlay2"
}
```

### The `docker:dind` Service

It needs no storage option: the image declares the volume itself. This holds for a service in GitHub Actions and in GitLab CI.

### Not `vfs`

`vfs` starts without a volume, but it stores a full copy of the file system for each image layer. Measured with Docker 29.10 in one test host that pulls `prom/prometheus:v3.0.0`, `grafana/grafana:11.3.1` and `grafana/loki:3.3.0`: 5.0 GB written to the disk with `vfs`, 1.1 GB with `overlay2` on a volume (`wbytes` in the `io.stat` of the container). A Molecule pipeline with several test hosts wrote about 74 GB with `vfs` and 18 GB without it. That wears out the SSD of a runner. Use `vfs` only where no volume is possible.

## Systemd in Containers

When testing with containers that run systemd (e.g., Molecule testing on systemd-based OS images), additional configuration is required:

```yaml
# molecule/default/molecule.yml
platforms:
  - name: instance
    image: geerlingguy/docker-debian12-ansible:latest
    command: /lib/systemd/systemd
    privileged: true
    cgroupns_mode: host
    tmpfs:
      - /run
      - /run/lock
    volumes:
      - /sys/fs/cgroup:/sys/fs/cgroup:rw
```

### Why These Settings

| Setting | Purpose |
|---------|---------|
| `command: /lib/systemd/systemd` | Starts systemd as PID 1 |
| `privileged: true` | Grants access to host devices and cgroups |
| `cgroupns_mode: host` | Shares host cgroup namespace (required for cgroup v2) |
| `tmpfs: /run, /run/lock` | Provides writable tmpfs for systemd runtime state |
| `volumes: /sys/fs/cgroup` | Mounts cgroup filesystem read-write |

## Privileged Mode

### When It Is Needed

- **Docker-in-Docker**: The inner Docker daemon needs to create network namespaces, mount filesystems, and manage cgroups
- **Systemd containers**: systemd requires cgroup access and device control
- **iptables/networking**: Containers that modify firewall rules or create network bridges

### Security Implications

- `--privileged` disables all security confinements (AppArmor, seccomp, capabilities)
- The container can access **all host devices** and modify the host kernel
- In CI, this is generally acceptable because the runner is ephemeral
- In production, **never** use `--privileged` — use specific `--cap-add` flags instead

```yaml
# Production alternative: grant only needed capabilities
docker run --cap-add SYS_ADMIN --cap-add NET_ADMIN --security-opt apparmor=unconfined myimage
```

## Alternative Approaches

### Docker Socket Mounting

Mount the host's Docker socket instead of running a full inner daemon:

```yaml
# The container uses the HOST's Docker daemon
docker run -v /var/run/docker.sock:/var/run/docker.sock myimage
```

**Pros**: No overlay-on-overlay issue, faster, less resource usage
**Cons**: Containers share the host daemon — no isolation, cleanup is shared, security risk (container can control host Docker)

**Bind-mount paths are resolved on the host.** The host daemon interprets every
`-v`/`--mount` source path, so a file the calling container created in its own
filesystem (its `/tmp`, say) does not exist for it, and where the same path
exists on the host, the host's file is mounted instead without an error. The error then points the
wrong way: with a missing source, `-v` creates an empty root-owned directory at
that path on the host, and mounting it onto a file in the image fails with
`not a directory: Are you trying to mount a directory onto a file (or
vice-versa)?` (measured on Docker Engine 29.9.2; remove the stray directory on
the host afterwards). It reads like a defect in the mounted artifact and is
only the environment. Run checks that start containers **and** bind-mount files
into them on the host itself; operations that only call the API without a bind
mount work from inside the container.

### Podman Rootless

Podman runs without a daemon and supports rootless nested containers:

```yaml
# GitHub Actions
- name: Test with Podman
  run: |
    podman run --rm --privileged \
      -v ./:/workspace:Z \
      quay.io/podman/stable \
      podman build /workspace
```

### Buildah for Image Builds

If you only need to build images (not run containers), Buildah avoids DinD entirely:

```yaml
- name: Build with Buildah
  run: |
    buildah bud -t myimage:test .
    buildah push myimage:test docker-daemon:myimage:test
```

## Complete CI Example: Molecule with DinD

```yaml
name: Ansible Role CI

on: [push, pull_request]

jobs:
  molecule:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        distro:
          - debian12
          - ubuntu2404
          - rockylinux9

    steps:
      - uses: actions/checkout@v4

      - name: Set up Python
        uses: actions/setup-python@v5
        with:
          python-version: "3.12"

      - name: Install dependencies
        run: pip install molecule molecule-plugins[docker] ansible

      - name: Run Molecule
        run: molecule test
        env:
          MOLECULE_DISTRO: ${{ matrix.distro }}
```

The platform comes from [Systemd in Containers](#systemd-in-containers), the volume and the prepare step from [overlay2 on a volume](#solution-overlay2-on-a-volume).

## Local test runs and disk space

Running container-based test suites locally — Molecule with `geerlingguy` systemd images, repeated nested builds, or rebuilding a CI image between iterations — creates a **fresh image and overlay layer per converge or rebuild**. These accumulate fast and can fill the host disk within a handful of runs. When the disk fills, even diagnostic commands fail to write their output, so you lose the very information needed to recover — prevention beats recovery.

**Before launching** a container test suite, check free space on the Docker storage filesystem:

```bash
df -h $(docker info -f '{{.DockerRootDir}}')
```

**Before `molecule test` or `molecule destroy`**, run `docker ps -a`. Both commands remove containers by the name of the platform in `molecule.yml`, so the container of another run with the same name goes too. When the list shows one with this name that you did not start, ask first.

**After each run**, remove your own run's containers and images immediately — do not defer cleanup to the end of the session, by which point the disk may already be full. Give each run a label and a builder of its own, so that the cleanup leaves the containers, images and build cache of others alone:

```bash
RUN="mytest-$(date +%s)-$$"
docker buildx create --name "$RUN"
docker buildx build --builder "$RUN" --load --label run="$RUN" -t "$RUN" .
docker run --label run="$RUN" "$RUN"

docker ps -aq --filter label=run="$RUN" | xargs -r docker rm -fv
docker image prune -af --filter label=run="$RUN"
docker buildx rm "$RUN"            # deletes the build cache of this run
```

`docker rm -v` takes the unnamed volumes of the container along. A container that Compose recreated is an exception: it mounts the old unnamed volume by its name, and `docker rm -v` keeps it without a message. For such a container, list the volumes before the removal, and afterwards remove those that your task created with `docker volume rm <name>`:

```bash
docker inspect <container> --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}'
```

Molecule sets no label of your run. After the check of the names, run `molecule destroy`, then remove the image that it built: `docker image rm molecule_local/<image>`. `molecule destroy` keeps unnamed volumes unless the platform in `molecule.yml` has `keep_volumes: false`.

`docker container prune` without a label filter removes every stopped container on the host. With the label of your run it removes only your containers, but it leaves their unnamed volumes behind. Those volumes do not carry the label of the run, so no filter tells them from the volumes of other projects. Do not follow up with `docker volume prune`: it deletes the unnamed volumes of every project that no container uses, also with `--filter label=com.docker.volume.anonymous`, and nothing restores them.

Do not run `docker builder prune` either: it empties the build cache of all projects, and the next build of each one is slower. `docker buildx rm "$RUN"` deletes the cache of your run.

Pruning per-run keeps the working set small and surfaces a real disk problem early, while diagnostic commands can still write output.

## Troubleshooting

| Error | Cause | Fix |
|-------|-------|-----|
| `mount: overlay: invalid argument` | Overlay-on-overlay | Volume for `/var/lib/docker` and `storage-driver: overlay2` |
| `Cannot connect to Docker daemon` | Docker not started in container | Ensure `--privileged` and daemon is running |
| `failed to create shim task` | Missing cgroup access | Add `cgroupns_mode: host` and cgroup volume |
| `System has not been booted with systemd` | systemd not PID 1 | Set `command: /lib/systemd/systemd` |
| `OCI runtime error: container_linux.go` | Insufficient permissions | Add `--privileged` or specific `--cap-add` |
