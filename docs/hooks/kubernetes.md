# Pods on a Kubernetes node

A recipe of [Snapshot hooks](../hooks.md).

> [!IMPORTANT]
> This recipe is only an example, provided without warranty. Adapt it to your environment, test it, and
> check that you can restore your snapshots before you rely on them.

On a Kubernetes node, a pod's persistent volume is a BSU volume attached to the node by the
[OSC BSU CSI driver](https://github.com/outscale/osc-bsu-csi-driver). When OUTSCALE snapshots it, the host
asks the agent to run the hooks as on any VM, and the pod keeps writing to the volume which 
makes the snapshot *crash-consistent*.

The three `pod-exec` hooks make the snapshot *application-consistent*: they run commands inside the pod, to
pause the workload before the freeze and resume it after the thaw. The commands come from the pod's
annotations, so they travel with the workload and you can change them without touching the node.

- In begin, before `50-fsfreeze` freezes the volume, `40-pod-exec` runs the pod's begin command: flush and
  pause the workload, so that its files hold no half-written change.
- In commit, when the snapshot has started, `90-pod-exec` runs the pod's commit command. It is optional:
  the volume must stay quiet until the completed phase, so this command must not resume writes.
- In completed, after `50-fsfreeze` has thawed the volume, `90-pod-exec` runs the pod's completed command:
  resume the workload.

The node needs `crictl` and `jq`, and the container needs `env` and the programs that the commands run.

- [The annotations](#the-annotations)
- [Enabling the hooks](#enabling-the-hooks)
- [What the hooks do](#what-the-hooks-do)
- [Connecting to the container runtime](#connecting-to-the-container-runtime)
- [Testing](#testing)
- [If something goes wrong](#if-something-goes-wrong)
- [Limits](#limits)

---

## The annotations

| Annotation on the pod | Value | Effect |
|---|---|---|
| `snapshot.bsu.csi.outscale.com/begin-command` | JSON argv array | `40-pod-exec` runs it in begin, before the freeze. |
| `snapshot.bsu.csi.outscale.com/commit-command` | JSON argv array | `90-pod-exec` runs it in commit, when the snapshot has started. |
| `snapshot.bsu.csi.outscale.com/completed-command` | JSON argv array | `90-pod-exec` runs it in completed, after the thaw. |
| `snapshot.bsu.csi.outscale.com/container` | container name | The container to run the commands in. Without it, the pod's first container. |

Each command is a JSON array of strings, the argv of one program, without a shell. A pod that flushes and
pauses itself, for example:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: db
  annotations:
    snapshot.bsu.csi.outscale.com/begin-command: '["myappctl","pause"]'
    snapshot.bsu.csi.outscale.com/completed-command: '["myappctl","resume"]'
    snapshot.bsu.csi.outscale.com/container: myapp
spec:
  containers:
    - name: myapp
      image: example/myapp
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: db-data
```

Set the annotations on the pod itself: directly in `metadata.annotations` for a bare pod, in
`spec.template.metadata.annotations` for a Deployment or a StatefulSet. The hooks read them at every
snapshot, so changing a command needs no change on the node.

The arguments may use `${VOLUME_ID}`, `${SNAPSHOT_ID}`, `${MOUNT_POINT}`, `${PHASE}`, `${FREEZE_TARGET}`
and `${POD_UID}`. Each `${NAME}` is replaced with its value before the command runs; an unknown `${NAME}`
is left as is. The same names are also in the command's environment:

```yaml
    snapshot.bsu.csi.outscale.com/begin-command: '["sh","-c","myappctl pause; echo paused for ${SNAPSHOT_ID}"]'
```

---

## Enabling the hooks

The packages install the hooks disabled. Enable the three `pod-exec` hooks and the freeze, as in the
[quick start](../hooks.md#quick-start-crash-consistent-snapshots):

```bash
sudo ln -s 40-pod-exec.disable /etc/guest-agent/snapshot.d/40-pod-exec
sudo ln -s 50-fsfreeze.disable /etc/guest-agent/snapshot.d/50-fsfreeze
sudo ln -s 90-pod-exec.disable /etc/guest-agent/snapshot-commit.d/90-pod-exec
sudo ln -s 50-fsfreeze.disable /etc/guest-agent/snapshot-completed.d/50-fsfreeze
sudo ln -s 90-pod-exec.disable /etc/guest-agent/snapshot-completed.d/90-pod-exec
```

No restart is needed. Enable them on every node where the pod may run: the annotations travel with the
pod, the hooks do not.

A volume that belongs to no pod, and a pod without the annotations, are left alone: the hooks log
`skip exec` and succeed. Enabling them is safe on nodes that run other workloads.

---

## What the hooks do

At each snapshot, for each volume, the hooks find the pod through kubelet's directory for it. They look
among the volume's [mount points](../hooks.md#helpers-in-libsh) for one under `/var/lib/kubelet/pods/`, in
a `…/pods/<pod-uid>/volumes/…` path, which gives the pod's UID and the mount point that `50-fsfreeze`
freezes. Then the `pod-exec` hooks:

1. Find the pod's sandbox with `crictl`, by its `io.kubernetes.pod.uid` label.
2. Read the phase's command from the pod's annotations, and the container name.
3. Expand the [variables](#the-annotations) and run the command in the container with `crictl exec`, the
   variables also in its environment.

In run order:

| Phase | Hook | What it runs |
|---|---|---|
| begin | `40-pod-exec` | the pod's begin command |
| begin | `50-fsfreeze` | freezes the volume's filesystem |
| commit | `90-pod-exec` | the pod's commit command |
| completed | `50-fsfreeze` | thaws the volume's filesystem |
| completed | `90-pod-exec` | the pod's completed command |

The numbers matter: `40-…` runs before `50-fsfreeze` freezes, and in completed, `90-…` runs after
`50-fsfreeze` has thawed, so the workload never resumes on a frozen filesystem.

---

## Connecting to the container runtime

Hooks run as root, in the agent's sandbox.

- **`crictl` and `jq` must be installed on the node.** `crictl` is part of
  [cri-tools](https://github.com/kubernetes-sigs/cri-tools). The [dry run](#testing) shows whether the
  hooks can use them.
- **By default**, the hooks talk to containerd, through `unix:///run/containerd/containerd.sock`. For
  another CRI runtime or socket, set `CONTAINER_RUNTIME_ENDPOINT` in the agent's environment:

  ```bash
  sudo systemctl edit guest-agent
  ```

  ```ini
  [Service]
  Environment=CONTAINER_RUNTIME_ENDPOINT=unix:///run/crio/crio.sock
  ```

- **In the container**, the commands run with the variables in their environment, which the hooks set with
  `env`: the image needs the `env` command (busybox and coreutils both have it).

---

## Testing

Run the [dry run](../hooks.md#dry-run). It runs the pod's commands for real and freezes the volume for 10
seconds. Without the begin annotation, it prints:

```
== begin 40-pod-exec
snapshot-hook[begin]: no annotation snapshot.bsu.csi.outscale.com/begin-command (skip exec)
```

With it, it prints the command it runs:

```
== begin 40-pod-exec
snapshot-hook[begin]: crictl exec container=8f2a… env=VOLUME_ID=vol-test SNAPSHOT_ID=snap-test MOUNT_POINT=/dev/xvdb PHASE=begin FREEZE_TARGET=/var/lib/kubelet/pods/… POD_UID=… cmd=myappctl pause
```

During a real snapshot, the journal shows the same lines, one command per volume and per phase, followed
by what the command writes to its standard error:

```
hook stderr phase=begin script=/etc/guest-agent/snapshot.d/40-pod-exec: snapshot-hook[begin]: crictl exec container=8f2a… cmd=myappctl pause
hook stderr phase=completed script=/etc/guest-agent/snapshot-completed.d/90-pod-exec: snapshot-hook[completed]: crictl exec container=8f2a… cmd=myappctl resume
```

---

## If something goes wrong

The hook's journal line gives the error:

| Error | Cause |
|---|---|
| `no pod uid for device (skip exec)` | The volume's mount points hold no kubelet pod directory: no pod of this node mounts the volume. The hook succeeds and does nothing. |
| `no annotation … (skip exec)` | The pod has no command for that phase. The hook succeeds and does nothing. |
| `no CRI sandbox for pod uid=…` | The pod is not running on the node: `crictl` found no ready sandbox with that UID. |
| `no container id (name=…)` | The `container` annotation names a container that the pod does not have, or the pod has no running container. |
| `empty command array in …` | The annotation is not a non-empty JSON array of strings. |
| `missing command: crictl`, or `missing command: jq` | Install it on the node: see [Connecting to the container runtime](#connecting-to-the-container-runtime). |
| `Config "/etc/crictl.yaml" does not exist …` | Harmless: `crictl` found the runtime through `CONTAINER_RUNTIME_ENDPOINT` anyway. A `/etc/crictl.yaml` silences the warning. |
| The command's own error, on the lines just before | The command failed in the container. The hook fails too, and the failure is reported to the host. |

---

## Limits

- **The commands run in the pod's container.** The image must contain the programs they call, `env`, and,
  for `["sh","-c",…]`, a shell. A JSON argv runs directly, without a shell.
- **The pod must be running on the node.** Its sandbox must be ready; otherwise the hook fails, and the
  failure is reported to the host.
- **One pod per volume.** When several pods mount the same volume, the hooks run the commands of the pod
  whose kubelet directory they find first. They cannot choose which one.
- **A pod that uses several volumes of the snapshot runs its commands once per volume,** as the hooks run
  once per volume. Make the commands harmless when they run twice.
- **The begin command takes part of the deadline.** All begin hooks share one deadline: keep the command
  well under it, so that `50-fsfreeze` still has time to run. Commit and completed hooks get 30 seconds
  per volume: see [Time limits](../hooks.md#time-limits).
- **Writes wait for the whole snapshot,** which can last minutes, as with `50-fsfreeze` alone.
