# History

The first attempt at this port, kept for the record. None of it is applied
to the tree in this repository.

## Where it ended up

Every cause in the table below is gone from the current tree, and the
kernel now boots on the handset: the bootloader hands over, the console
comes up, the watchdogs are fed and the heartbeat counts. The same tree
is what CI builds, what the artifacts publish and what gets flashed, so
the failures recorded here are failures of the *first* tree, not of this
one.

What is still missing is everything above the kernel: a userspace, touch,
the radio. See the README for where that stands.

## What happened

An earlier kernel was built as a separate source tree with a patch series
applied on top, flashed to the handset fifteen times, and rolled back every
time. The phone never reached an `/init` that stayed alive. The causes were
found one at a time, each one masking the next:

| Symptom | Cause |
| --- | --- |
| Screen froze during console setup | DECON handover removed the framebuffer before it had validated |
| Boot died at the first `tty0` write | The same DECON path, under the console lock |
| Reset loop, no logs | S-Boot's multistage watchdog was never fed |
| Nothing at all on the screen | `/init` wrote to `/dev/kmsg` before `devtmpfs` was mounted |
| Hang during the SD probe | The microSD host's register window overlapped the UFS and PCIe windows |
| Synchronous abort at `exynos_usi_probe` | A fingerprint sensor node that the stock device tree does not have |

## What is here

| Path | Contents |
| --- | --- |
| [`first-attempt.md`](first-attempt.md) | The running log of that series: what was flashed, what the device said, what was changed |
| [`patch-series/`](patch-series/) | The patch series of that attempt, in order |
| [`releases/`](releases/) | Its release notes |

## Why it is kept

Every one of those failures cost a flash cycle, and the reasoning is the
useful part: the phone is the only instrument that can answer these
questions, and a silent failure there is indistinguishable from a working
one. The current tree removes each of those causes by construction — no
DECON handover, no SD host node, no fingerprint node, the watchdog stopped
and fed, `devtmpfs` mounted before the first write — and the CI gates exist
so that the build stops telling the story that the device has to.

Read it before changing anything about the boot path. The failure modes are
already documented; rediscovering them on the handset is expensive.
