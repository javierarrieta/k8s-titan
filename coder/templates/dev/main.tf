terraform {
  required_providers {
    coder = {
      source = "coder/coder"
      # Bounded for the reason the block below records, and by an incident of its own. `>= 1.0.0`
      # let every push re-resolve to the newest 2.x, and 2.17.0 had marked coder_agent.dir
      # deprecated, so a template that was quiet in May emitted three warnings in October with no
      # commit to show for it. `~> 2.19` admits the 2.x minor that reverts that deprecation and
      # stops a 3.0 - where a removal would land - from arriving unreviewed. The lock file cannot
      # do this job: .gitignore excludes it, so nothing here pinned anything before this line.
      version = "~> 2.19"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
      # Pinned to the 3.x line rather than the plan's ">= 2.23.0". The pod and PVC schemas differ
      # between 2.x and 3.x - wait_for_rollout, wait_for_delete and wait_for_bound are 2.x-only -
      # and a range whose lower bound has a different schema than its upper bound is a template
      # that validates today and breaks when the resolver moves. 3.x is what `>= 2.23.0` already
      # resolves to.
      version = "~> 3.3"
    }
  }
}

# No host, no credentials: the kubernetes provider falls back to the in-cluster config of the
# pod running this terraform, which is the coder server pod, whose ServiceAccount is bound to
# the Role in apply/50-apps/coder/workspaces.yaml. That Role is the fence - it grants pods and
# persistentvolumeclaims in coder-workspaces and nothing else, so a template cannot reach
# databases or auth no matter what is written here.
provider "coder" {}
provider "kubernetes" {}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# A selectable size on the Retain class (data.coder_parameter.disk, 40 Gi by default). This is the
# resource the spec's whole accepted-risk argument sits
# on: it is not backed up (spec C2), and Retain is what stands between a wrong `kubectl delete
# pvc` and a lost home directory. Task 9 proves the provisioner honours it.
resource "kubernetes_persistent_volume_claim_v1" "home" {
  # false, and it is not a loosening. local-path-retain is volumeBindingMode:
  # WaitForFirstConsumer (read from the StorageClass), so the PVC cannot bind until a pod that uses
  # it is scheduled — and that pod is the very next resource in this graph. With wait_until_bound =
  # true, terraform blocks on the PVC forever, the pod is never created, and coder's 5-minute build
  # deadline kills it. The live failure did not even look like this: the provider surfaced it as
  #   client rate limiter Wait returned an error: context deadline exceeded
  # on the PVC block, because the attribute's whole job is polling the API until it binds and the
  # polling is what ran out of time. The PVC event said the actual reason the whole time:
  #   WaitForFirstConsumer  waiting for first consumer to be created before binding
  # Binding is still enforced, just by the kubelet: the pod will not reach Running until the volume
  # is attached and mounted, and coder's own agent connection is what gates workspace readiness.
  wait_until_bound = false
  metadata {
    name      = "coder-${data.coder_workspace.me.id}-home"
    namespace = "coder-workspaces"
    labels = {
      creator = data.coder_workspace_owner.me.name
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "local-path-retain"
    resources {
      requests = { storage = "${data.coder_parameter.disk.value}Gi" }
    }
  }
}

# The image is a parameter rather than a literal because the whole point of a baked workspace image
# is that software ships by rebuilding it; pinning it in source would mean a git commit per image bump
# and a template push is already that. Default is 0.0.12, read from the GHCR tag list
# (`/v2/.../tags/list`, highest semver) rather than copied from coder-templates, which still pins
# 0.0.7. The repo is public-readable — verified with an anonymous pull token — so no imagePullSecret.
# 0.0.12 is the first image carrying rootless podman, which is what lets a workspace run its own
# postgres:18 for tests instead of testing against a different engine than production.
data "coder_parameter" "workspace_image" {
  name         = "workspace_image"
  display_name = "Workspace image"
  description  = "Workspace container image (registry/repo:tag)"
  type         = "string"
  default      = "ghcr.io/javierarrieta/coder-workspaces-nix:0.0.12"
  mutable      = true
}

# Cores, memory and disk are parameters rather than literals, but the menu's ceiling is the
# per-workspace budget from spec §9.1 (4 CPU / 8 Gi / 40 Gi), not a preference: the ResourceQuota in
# apply/50-apps/coder/workspaces.yaml is 8 CPU / 16 Gi / 80 Gi for two workspaces and the
# LimitRange there caps a PVC at 40 Gi. Two workspaces at the top of either menu fill the quota
# exactly; anything above it would be a selector that produces a Forbidden or a Pending pod, which
# is a worse failure than not offering the choice. Defaults are half the ceiling so two workspaces
# at defaults sit at half the quota and a third can still start.
#
# Requests and limits are set to the same value, so the pod is Guaranteed QoS. That is deliberate
# and it is what makes the number mean something: a Burstable pod's CPU shares are proportional to
# its *request*, so a request below the limit is a promise the scheduler keeps and the quota is
# charged against requests regardless.
#
# Cores and memory are mutable, meaning changeable after creation, and "changed" means "applied by a
# restart". The mechanism is worth stating exactly, because the obvious alternative is a trap.
#
# Kubernetes 1.35 — titan is v1.35.8+k3s1, read from the node, not assumed — made container
# resources mutable on a running pod: in-place pod resize is stable and locked on, Guaranteed pods
# included, and this pod is Guaranteed with requests == limits, which is the one invariant a resize
# must preserve. So a live resize is possible here, and is deliberately not what this template relies
# on. The pinned kubernetes provider 3.3.0 cannot express resizePolicy at all — its container
# block_types are env, env_from, lifecycle, liveness_probe, port, readiness_probe, resources,
# security_context, startup_probe, volume_device and volume_mount, with no resize_policy, and
# RestartContainer appears nowhere in the vendored binary — so a memory shrink would use the default
# NotRequired policy, which is best-effort and parks in "In Progress" when usage already exceeds the
# new limit. Coder would display 4 Gi on a container still capped at 8 and terraform would call that
# a success. A restart has no such window: coder stops the workspace before starting it with the new
# parameters (coder#22020, fixed by coder#23541 merged 2026-04-01, and titan runs 2.37.4), the pod is
# count = start_count so it is destroyed outright, and the new pod is admitted into a namespace where
# this workspace's own quota has already been released. Disk stays immutable for a harder reason —
# see below.
#
# One caveat: coder#23541 landed in the experimental parameters page. Stopping the workspace by hand
# before changing cores or memory is still the instruction to give people, and it costs nothing.
data "coder_parameter" "cpu" {
  name         = "cpu"
  display_name = "Cores"
  description  = "vCPU cores, requested and limited (Guaranteed QoS). Two workspaces at 4 fill the namespace quota. Changing this restarts the workspace."
  type         = "number"
  default      = "2"
  mutable      = true
  form_type    = "radio"
  order        = 1

  option {
    name  = "1 core"
    value = "1"
  }
  option {
    name  = "2 cores"
    value = "2"
  }
  option {
    name  = "4 cores"
    value = "4"
  }
}

data "coder_parameter" "memory" {
  name         = "memory"
  display_name = "Memory (GiB)"
  description  = "Memory in GiB, requested and limited. Two workspaces at 8 fill the namespace quota. Changing this restarts the workspace."
  type         = "number"
  default      = "4"
  mutable      = true
  form_type    = "radio"
  order        = 2

  option {
    name  = "2 GiB"
    value = "2"
  }
  option {
    name  = "4 GiB"
    value = "4"
  }
  option {
    name  = "8 GiB"
    value = "8"
  }
}

# Disk is selectable at creation and one-way afterwards, and the reason is a live field rather than
# a convention: local-path-retain ships allowVolumeExpansion: false (apply/20-infra/storage-retain.yaml),
# so the API server refuses any change to a bound claim's size. monotonic = "increasing" is coder's
# own tool for exactly this shape ("resources that can't be shrunk or grown without implications,
# like disk volume size") and it stops a user from picking 10 Gi over an existing 40 Gi home.
#
# The default is deliberately NOT half the ceiling, unlike cores and memory. An existing workspace
# takes a new parameter's default on its next build, so a 20 Gi default would have terraform plan a
# 40Gi -> 20Gi shrink on every home already on the cluster and the API server would reject the
# build. 40 Gi keeps every existing home's plan empty; anyone creating a new workspace can pick less.
# Growing a home past its creation size is spec §14's deferred StorageClass item, not a template edit.
# mutable = false is written out rather than left at the provider default because the other two in
# this file are true, and a reader should not have to know the default to see the rule.
data "coder_parameter" "disk" {
  name         = "disk"
  display_name = "Home disk (GiB)"
  description  = "Home volume size, chosen at creation. It cannot be grown or shrunk afterwards: local-path-retain does not support expansion. Not backed up."
  type         = "number"
  default      = "40"
  mutable      = false
  form_type    = "radio"
  order        = 3

  validation {
    monotonic = "increasing"
  }

  option {
    name  = "10 GiB"
    value = "10"
  }
  option {
    name  = "20 GiB"
    value = "20"
  }
  option {
    name  = "40 GiB"
    value = "40"
  }
}

resource "coder_agent" "dev" {
  # `arch` is required by the coder provider schema and the plan omitted it, which fails the push.
  # amd64 is not a guess: the sole node reports status.nodeInfo.architecture=amd64.
  os   = "linux"
  arch = "amd64"

  # Matches the image's WorkingDir and the PVC mount. Without it the agent falls back to
  # usershell.ResolveWorkingDirectory -> os.UserHomeDir(), which is $HOME, and this container sets
  # no HOME (the pod's env block carries only CODER_AGENT_TOKEN) — so the landing directory would
  # be whatever the runtime infers from the image's numeric User=1000:1000. Anything the agent
  # drops off the PVC dies with the pod, so this stays explicit.
  #
  # Provider 2.17-2.19 answer this line with three deprecation warnings. They are noise, not debt,
  # and the reason is upstream's: the deprecation (terraform-provider-coder#507, May 2026) existed
  # only because a non-$HOME dir broke Coder Desktop's Mutagen file sync. That bug is fixed in
  # coder/mutagen#10, so #549 (2026-10-06) reverted the deprecation outright. That fix is tagged
  # v2.20.0-pre0 alone and the registry has no stable 2.20.0, so `~> 2.19` still resolves to 2.19.0
  # and these three warnings persist until 2.20.0 ships - then they go away with no edit here.
  # There is no successor field to migrate to, so do not "fix" this line by
  # dropping dir or setting it to "$HOME" — the provider never expands that string, Stat("$HOME")
  # fails and it silently falls back to home.
  dir = "/home/coder"

  # Config-only home-manager, same contract as the podman template: software comes from the image,
  # home-manager ships dotfiles and program settings and installs nothing. It still has to *build*
  # its generation into the nix store, which is why the container boots as root and hands uid 1000
  # write access to /nix before the agent ever runs (see the pod command).
  #
  # Failure is logged rather than fatal: a broken flake should leave a usable workspace, not a
  # workspace that never reaches connected.
  #
  # The flake attribute is NOT the one the podman template uses, and the two cannot share one.
  # nixos-configurations bakes pi's inference endpoint (~/.pi/agent/models.json) at eval time and
  # lets the declared value win over the file on every switch, so the endpoint has to be chosen
  # per network location rather than fixed up at runtime. `coder-workspace` points it at
  # host.containers.internal, which is podman's gateway to llm01 and does not resolve in a k8s pod
  # at all; `coder-workspace-titan` reaches the same service over the WireGuard mesh instead. See
  # home/hosts/coder-workspace-titan/userOptions.nix in that repo.
  #
  # Ordering: that attribute has to exist on nixos-configurations' default branch before this is
  # pushed, or the switch fails and every workspace silently boots with stale dotfiles -- the
  # non-fatal branch above makes a wrong attribute name invisible except in ~/.hm-switch.log.
  startup_script = <<-EOT
    #!/bin/bash
    set -uo pipefail
    if ! home-manager switch -b pre-hm --flake github:javierarrieta/nixos-configurations#coder-workspace-titan >> /home/coder/.hm-switch.log 2>&1; then
      echo "hm-switch failed $(date -u +%FT%TZ)" >> /home/coder/.hm-switch.log
    fi
    # Rex has no systemd user service to enable here (this pod runs only the
    # Coder agent, no systemd), so start the personal server from the startup
    # script. The binary lives on the home PVC (~/.local/bin from install.sh
    # --user), not in the image, so guard on its existence: `rex server start`
    # daemonizes and is idempotent when a server is already running.
    if [ -x /home/coder/.local/bin/rex ]; then
      /home/coder/.local/bin/rex server start >> /home/coder/.rex-server.log 2>&1 || true
    fi
  EOT

  env = {
    GIT_AUTHOR_NAME     = data.coder_workspace_owner.me.name
    GIT_AUTHOR_EMAIL    = data.coder_workspace_owner.me.email
    GIT_COMMITTER_NAME  = data.coder_workspace_owner.me.name
    GIT_COMMITTER_EMAIL = data.coder_workspace_owner.me.email
    NIX_PATH            = "nixpkgs=https://github.com/NixOS/nixpkgs/archive/nixos-unstable.tar.gz"
  }

  # interval and timeout are SECONDS in the coder provider schema, not milliseconds - checked
  # in provider/agent.go: "The interval in seconds at which to refresh this metadata item".
  # The plan had 10000 for both, which is a 2.8-hour refresh and a 2.8-hour allowance for a
  # command that prints a number: the panel would have looked frozen and nothing would have
  # errored. `coder stat cpu` exists (cli/stat.go) and returns in milliseconds.
  metadata {
    display_name = "cpu"
    key          = "cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 5
  }

  metadata {
    display_name = "memory"
    key          = "mem"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 5
  }
}

resource "kubernetes_pod_v1" "dev" {
  # The pod is the compute, so it must exist only while the workspace is started. Without this the
  # pod survives `coder stop` entirely — which is what happened on the live cluster: coder reported
  # "stopped", the pod stayed Running, and 4 CPU / 8Gi stayed charged against the namespace quota
  # forever. The PVC deliberately has no count (it is the persistent half); the pod must have it.
  count = data.coder_workspace.me.start_count
  # No wait_for_rollout / wait_for_delete: 3.x dropped both (its only top-level attributes are
  # `id` and `target_state`, read from the provider schema). The plan carried them from 2.x and
  # `tofu validate` rejected them. coder's own agent connection is what waits for the workspace to
  # be usable, so nothing here was relying on the removed blocking behaviour.
  metadata {
    name      = "coder-${data.coder_workspace.me.id}"
    namespace = "coder-workspaces"
    labels = {
      app     = "coder-workspace"
      coder   = "true"
      creator = data.coder_workspace_owner.me.name
    }
  }
  spec {
    # snake_case, not the API's camelCase — the provider schema for kubernetes_pod_v1 lists
    # automount_service_account_token under spec, and the camelCase form fails `tofu validate`.
    # The workspace pod has no business talking to the API server, and the coder server's own
    # ServiceAccount is what terraform runs as — not something a workspace should inherit by default.
    automount_service_account_token = false

    container {
      name  = "dev"
      image = data.coder_parameter.workspace_image.value

      # Boots as root, grants uid 1000 the nix store, drops, then runs the agent. This is the podman
      # template's approach and it is not cargo-culted: an initContainer cannot do this, because a
      # container's filesystem writes are invisible to its siblings — only volumes are shared — so
      # the chown has to happen in the same filesystem the agent will run in.
      #
      # The chowns are top-level on purpose. `chmod u+rwx /nix/store` lets uid 1000 add store paths,
      # which is what `nix-shell -p` and `home-manager switch` need; existing paths stay root-owned
      # and read-only, as they should be. A recursive chown of /nix/store is both slow and wrong.
      # /home/coder is chowned top-level only too — coder-templates learned that a recursive chown of
      # a home volume blocks agent start for minutes.
      #
      # The init script goes through a file because coder-templates found an inline version crashing
      # container creation during their live spike.
      command = ["sh", "-c", <<-EOS
        cat > /tmp/agent-init.sh <<'AGENTINIT'
        ${coder_agent.dev.init_script}
        AGENTINIT
        chmod +x /tmp/agent-init.sh
        chown 1000:1000 /nix /nix/store || echo 'store setup failed'
        chmod u+rwx /nix/store || true
        mkdir -p /nix/var/nix
        chown -R 1000:1000 /nix/var /nix/var/nix
        chown 1000:1000 /home/coder
        exec setpriv --reuid=1000 --regid=1000 --init-groups /tmp/agent-init.sh
      EOS
      ]
      working_dir = "/home/coder"

      # runAsUser 0 overrides the image's declared `User: 1000:1000` (read from the image config:
      # User=1000:1000, Cmd=/bin/sh, WorkingDir=/home/coder). setpriv then drops to 1000.
      #
      # This is why the pod will keep failing PodSecurity `restricted` and always will: restricted
      # demands runAsNonRoot *and* capabilities drop:[ALL], and setpriv --reuid needs CAP_SETUID.
      # You cannot drop a capability you are about to use. coder-workspaces is warn-only, so it
      # schedules; if that namespace is ever moved to enforce, this pod needs a different design —
      # an image that ships /nix owned by 1000, which coder-workspaces could not do at build time
      # because the CI builder's /nix/store is a read-only virtiofs share.
      security_context {
        run_as_user  = 0
        run_as_group = 0
      }

      resources {
        requests = { cpu = "${data.coder_parameter.cpu.value * 1000}m", memory = "${data.coder_parameter.memory.value}Gi" }
        limits   = { cpu = "${data.coder_parameter.cpu.value * 1000}m", memory = "${data.coder_parameter.memory.value}Gi" }
      }

      volume_mount {
        name       = "home"
        mount_path = "/home/coder"
      }

      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.dev.token
      }
    }

    # No securityContext on the container beyond runAsUser, deliberately. See the comment above for
    # why capabilities drop:[ALL] is not available to a container that must setpriv down.
    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
      }
    }
  }
}

resource "coder_metadata" "home" {
  resource_id = kubernetes_persistent_volume_claim_v1.home.id
  item {
    key   = "storage class"
    value = "local-path-retain (Retain: a deleted PVC keeps its bytes, and it is not backed up)"
  }
  # The size is chosen once and cannot be changed afterwards, so it belongs on the resource card and
  # not only in the parameters form someone saw once.
  item {
    key   = "size"
    value = "${data.coder_parameter.disk.value} Gi (fixed at creation; this class cannot expand)"
  }
}
