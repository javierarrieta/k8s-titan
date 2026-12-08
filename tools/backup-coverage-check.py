#!/usr/bin/env python3
"""backup-coverage: every PVC that opted in is actually reachable by a backup runner.

Reads multi-document YAML on stdin - the concatenated `kubectl kustomize` output for every stage
directory, each build terminated by an explicit `---`, the same stream crd-check, namespace-check
and secret-refs consume. Built objects, not source files.

WHY THIS EXISTS. The backup stage stopped enumerating volumes and started discovering them: a PVC
opts in with `backup.titan.arrieta.eu/class`, and a per-namespace runner finds it at runtime. That
is what makes a coder workspace volume backuppable at all - its name is a UUID that changes when
the workspace is rebuilt, so no static manifest could name it - but it moves the scope decision
into an annotation, and an annotation only works if four separate things in three files agree:

  * the PVC carries the annotation;
  * that namespace has a `backup-discovery` CronJob, because a runner only sees PVCs in its own
    namespace and a PVC in an unrunnered namespace is silently never backed up;
  * that namespace is in the reflector-auto-namespaces list on BOTH backup-minio-secrets and
    backup-preflight, because the child job mounts a ConfigMap and reads a Secret that Reflector
    mirrors, and a child job whose namespace was forgotten lands in CreateContainerConfigError;
  * that namespace has the runner's ServiceAccount, Role and RoleBinding, which nothing can
    mirror because RBAC is namespace-local.

Every one of those four is a one-line edit in a different file, and every one of them fails the
same way: quietly, at 18:30 the next night, in a namespace nobody is looking at. `secret-refs`
cannot cover the third bullet - the jobs that reference the mirrored Secret are created at runtime
by the runner and are not in the tree, so the gate sees only the housekeeping jobs in `apps` and
is right to pass. That blind spot is this gate's reason for existing.

VACUITY. Refuses to report clean when it found no annotated PVCs or no runners. A tree where the
annotation was renamed, or where the backup stage was deleted, would otherwise pass by inspecting
nothing - the failure mode this repo has already been bitten by twice.

THE RUNTIME JOB, AND WHY IT IS CHECKED HERE. The runner shell script writes a Job manifest into
`kubectl apply -f -` from a heredoc at 18:30 every night. `make dry-run` cannot see it - the
manifest does not exist until the runner runs - so the one object in this feature that actually
touches the data is invisible to the only gate that knows the Kubernetes schema. That is not
hypothetical: the first version of this feature put `allowPrivilegeEscalation` and `capabilities`
in the POD securityContext, where the schema does not declare them, and `make dry-run` caught it
in the five static CronJobs and would have missed it in the child job forever. It is caught here
instead, by rendering the heredoc with dummy values and validating it offline. See
POD_SC_ALLOWED for what that check knows and why it knows it.

AND THE RESTIC PIN. Three files pin the restic image the backup jobs run - runner.yaml (five
references), housekeeping.yaml (two) and tools/backup-restore-drill.sh (one) - and nothing derived
any of them from the others. #368 found the drill script documenting a restic that production had
not run for sixteen days. check_restic_pins() below fails when those pins disagree, and the drill
script is the reason this check reads SOURCE files rather than the built stream: it belongs to no
kustomize build, so the stream this script's stdin carries cannot see it.

WHAT IT DOES NOT PROVE, and the honest limit is wide here. It proves the wiring agrees in the tree.
It cannot prove the annotation is on the live PVCs (coder's volumes are created at runtime and are
annotated by coder-templates, in another repo), that Reflector is healthy, that the credential
inside the mirrored Secret is the right one, or that a backup ever ran. The first two need a live
cluster and belong beside `make dry-run`, which needs an admin context; the last needs the restore
drill the spec says has not happened.
"""
import os
import re
import sys

import yaml

ANNOTATION = "backup.titan.arrieta.eu/class"
AUTO_NS = "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"
# Classes the runner knows how to schedule. A class outside this set is not a schedule the
# operator chose; it is a typo that the runner would happily treat as "some non-empty string" and
# back up with the default policy, which is a silent wrong answer rather than a loud one.
KNOWN_CLASSES = {"daily"}
SOURCE_NAMESPACE = "apps"

# Fields the API server declares on a POD securityContext (core.v1.PodSecurityContext). Anything
# else is a container-level field that landed one level too high, and the server-side-apply typed
# patch builder rejects the whole object for it: "field not declared in schema". This list is
# deliberately an allow-list and not a deny-list of the two fields that have already been gotten
# wrong once - the next mistake will not be one of these two.
POD_SC_ALLOWED = {
    "runAsNonRoot", "runAsUser", "runAsGroup", "fsGroup", "fsGroupChangePolicy",
    "supplementalGroups", "supplementalGroups", "seccompProfile", "seLinuxOptions",
    "sysctls", "appArmorProfile", "hostUsers", "windowsOptions", "seLinuxOptions",
}
# Container-level fields (core.v1.SecurityContext) that must live on the container instead. The
# child job drops ALL and adds DAC_OVERRIDE; if that ever migrates up to the pod it is both
# rejected by the API server and silently not what the pod runs with.
CONTAINER_SC_REQUIRED = {"allowPrivilegeEscalation", "capabilities"}


def fail(problems, msg):
    problems.append(msg)


# THE RESTIC PIN, KEPT IN THREE FILES. apply/70-backup/runner.yaml pins it five times (the
# discovery CronJob plus the heredoc's child-job containers), apply/70-backup/housekeeping.yaml
# twice, and tools/backup-restore-drill.sh once. Nothing derived any of them from the others, so
# when restic 0.20.0 landed the runner moved and the drill did not: the drill script documented a
# restic that production had not run for sixteen days, and a "verified restore" against it proved
# a mechanism the nightly jobs did not actually use. #368 fixed the value; this keeps it fixed.
#
# Checked from the SOURCE files, not the built stream, because the drill script is not part of any
# kustomize build - the built stream cannot see it at all. That is also why this is a regex and not
# a parse: each of the three is one obvious, greppable line, and a shape change fails loudly below
# rather than quietly reporting zero.
PINS = [
    ("apply/70-backup/runner.yaml", "RESTIC_IMAGE"),
    ("apply/70-backup/housekeeping.yaml", "image:"),
    ("tools/backup-restore-drill.sh", "RESTIC_IMAGE"),
]
PIN_RE = re.compile(r"restic/restic:(\d[\w.]*)(@sha256:[0-9a-f]{64})?")


def check_restic_pins(problems, root):
    """Every restic pin in the tree must be the same image string, tag AND digest.

    The digest is the load-bearing half - it is the only part that cannot silently move - but a
    tag/digest mismatch is checked too, because `restic/restic:0.20.0` with no digest at all is
    the pin the runner comment calls a drift waiting to happen. Vacuity: this refuses to pass
    having found no pins, the same rule the rest of this gate applies to the annotation path.
    """
    found = []
    for rel, anchor in PINS:
        path = os.path.join(root, rel)
        try:
            text = open(path, encoding="utf-8").read()
        except OSError as exc:
            fail(problems, f"the restic pin check cannot read {rel}: {exc}")
            continue
        hits = PIN_RE.findall(text)
        if not hits:
            fail(problems, f"{rel}: no restic/restic pin found - the shape changed or the file "
                           "moved; this check must not pass by seeing nothing")
            continue
        # No set() here: the count reported to the operator is the number of references, and
        # runner.yaml repeats the same line five times. Collapsing them made a green run report
        # 3 and hid whether all five had been seen.
        for tag, digest in hits:
            if not digest:
                fail(problems, f"{rel}: pinned restic/restic:{tag} with no @sha256 digest")
            found.append((rel, f"restic/restic:{tag}{digest}"))
    images = sorted({img for _, img in found})
    if len(images) > 1:
        detail = "; ".join(f"{rel} pins {img}" for rel, img in sorted(found))
        fail(problems, f"the restic pin disagrees across the tree ({len(images)} distinct "
                       f"images, e.g. {images[0]} and {images[-1]}): {detail}. #368 was this "
                       "exact drift - the drill script documented a restic the runners had not "
                       "run for sixteen days")
    return len(found)


def render_child_job(script):
    """Extract the heredoc the runner pipes into `kubectl apply -f -` and render it as YAML.

    Shell variables ($NS, $PVC, $DEADLINE, $RESTIC_IMAGE, ...) become a fixed dummy token: they
    never change the shape of the manifest, and the shape is the only thing being checked here.
    Escaped backslash-dollar sequences are the shell inside the rendered pod, not the runner's, and they
    survive as ordinary scalar text.
    """
    lines = script.split("\n")
    start = None
    for i, ln in enumerate(lines):
        if "<<EOF" in ln:
            start = i + 1
            break
    if start is None:
        return None, "no `<<EOF` heredoc found in runner.sh - the child job manifest is gone"
    body = []
    for ln in lines[start:]:
        if ln.strip() == "EOF":
            break
        body.append(ln)
    else:
        return None, "the runner.sh heredoc is unterminated"
    text = re.sub(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", "RENDERED", "\n".join(body))
    try:
        return yaml.safe_load(text), None
    except yaml.YAMLError as exc:
        return None, f"the rendered child job is not valid YAML - {exc}"


def check_child_job(job, problems):
    """Validate the runtime-generated Job against the two schema facts dry-run cannot reach."""
    if job is None or not isinstance(job, dict) or job.get("kind") != "Job":
        fail(problems, "could not render the child job from runner.sh, so its schema is unproven")
        return
    pod = ((job.get("spec") or {}).get("template") or {}).get("spec") or {}
    pod_sc = pod.get("securityContext") or {}
    illegal = sorted(set(pod_sc) - POD_SC_ALLOWED)
    if illegal:
        fail(problems, f"the child job's POD securityContext declares {illegal}, which "
                       "core.v1.PodSecurityContext does not declare. The API server rejects the "
                       "whole Job with 'field not declared in schema' - and because this manifest "
                       "is written at runtime, `make dry-run` never sees it: every backup would "
                       "fail the same way, every night, invisibly to every gate.")
    containers = pod.get("containers") or []
    if len(containers) != 1:
        fail(problems, f"the child job has {len(containers)} container(s), expected exactly 1")
    for c in containers:
        csc = c.get("securityContext") or {}
        missing = sorted(CONTAINER_SC_REQUIRED - set(csc))
        if missing:
            fail(problems, f"the child job container {c.get('name')} has no "
                           f"{', '.join(missing)} in ITS securityContext - those are container "
                           "fields and belong here, not on the pod")


def main():
    try:
        docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
    except yaml.YAMLError as exc:
        sys.exit(f"backup-coverage: cannot parse the built stream - {exc}")

    problems = []
    # The pin check reads source files, not stdin, so it runs before anything else consumes the stream.
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    n_pins = check_restic_pins(problems, root)
    annotated = {}       # namespace -> [pvc names]
    runners = set()
    mirrored = {}        # object name -> set(namespaces) from its reflector annotation
    identities = {}      # namespace -> set of kinds present for the runner identity

    for doc in docs:
        kind = doc.get("kind")
        meta = doc.get("metadata") or {}
        ns = meta.get("namespace") or "<no-namespace>"
        name = meta.get("name") or "<unnamed>"

        if kind == "PersistentVolumeClaim":
            cls = ((meta.get("annotations") or {}).get(ANNOTATION) or "").strip()
            if cls and cls != "none":
                annotated.setdefault(ns, []).append(name)
                if cls not in KNOWN_CLASSES:
                    fail(problems, f"PVC {ns}/{name} carries class '{cls}', which no runner "
                                   f"schedules (known: {', '.join(sorted(KNOWN_CLASSES))})")

        elif kind == "CronJob" and name == "backup-discovery":
            runners.add(ns)

        elif kind in ("Secret", "ConfigMap") and name in ("backup-minio-secrets", "backup-preflight"):
            raw = ((meta.get("annotations") or {}).get(AUTO_NS) or "").strip()
            mirrored[name] = {n.strip() for n in raw.split(",") if n.strip()}
            # Not an `elif` of its own: this branch already owns backup-preflight, and a later
            # `elif kind == "ConfigMap"` for the same object would be unreachable - which is how
            # this check passed four mutations on its first run while looking like it worked.
            if kind == "ConfigMap":
                child, err = render_child_job(((doc.get("data") or {}).get("runner.sh") or ""))
                if err:
                    problems.append(f"backup-preflight: {err}")
                else:
                    check_child_job(child, problems)

        elif kind in ("ServiceAccount", "Role", "RoleBinding") and name == "backup-runner":
            identities.setdefault(ns, set()).add(kind)

    if not annotated:
        sys.exit(f"backup-coverage: no PVC carries {ANNOTATION} - refusing to report clean. "
                 "Either nothing has opted in yet or the annotation was renamed; a gate that "
                 "inspects an empty set is worse than no gate.")
    if not runners:
        sys.exit("backup-coverage: no backup-discovery CronJob found - refusing to report clean.")
    if len(mirrored) < 2:
        sys.exit("backup-coverage: expected both backup-minio-secrets and backup-preflight to "
                 f"carry {AUTO_NS}; found {sorted(mirrored) or 'neither'}. Refusing to report "
                 "clean: the child jobs need both objects in their namespace.")

    # The two mirror lists are one decision written twice, which is this repo's favourite shape of
    # bug. They are compared rather than trusted.
    lists = list(mirrored.items())
    if lists[0][1] != lists[1][1]:
        fail(problems, f"the reflector mirror lists disagree: {lists[0][0]} covers "
                       f"{sorted(lists[0][1])} but {lists[1][0]} covers {sorted(lists[1][1])}. "
                       "A child job needs both objects present, so a namespace in only one is a "
                       "CreateContainerConfigError waiting for the night it runs.")
    mirrored_ns = set().union(*[set(v) for v in mirrored.values()]) | {SOURCE_NAMESPACE}

    for ns, pvcs in sorted(annotated.items()):
        if ns not in runners:
            fail(problems, f"{ns}: PVC(s) {pvcs} opted in but no backup-discovery CronJob runs "
                           "there, so nothing will ever find them")
        if ns not in mirrored_ns:
            fail(problems, f"{ns}: PVC(s) {pvcs} opted in but the namespace is not mirrored, so "
                           "the child job's Secret and ConfigMap will not exist there")

    for ns in sorted(runners):
        if ns not in mirrored_ns:
            fail(problems, f"{ns}: has a runner but is not mirrored, so its child jobs cannot "
                           "mount the scripts or read the credential")
        missing = {"ServiceAccount", "Role", "RoleBinding"} - identities.get(ns, set())
        if missing:
            fail(problems, f"{ns}: runner exists but {sorted(missing)} is missing, so the pod "
                           "cannot list PVCs or create jobs")

    if problems:
        print(f"backup-coverage: {len(problems)} problem(s)")
        for p in problems:
            print(f"  FAIL: {p}")
        sys.exit(1)

    total = sum(len(v) for v in annotated.values())
    print(f"backup-coverage: {total} opted-in PVC(s) across {len(annotated)} namespace(s); "
          f"{len(runners)} runner(s), {len(mirrored_ns)} mirrored namespace(s), every runner "
          f"has its identity and its mirrors; restic pin agrees across {n_pins} references "
          "in 3 files")


if __name__ == "__main__":
    main()
