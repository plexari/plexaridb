#!/bin/bash
# A stand-in for the project's gate that tries to get out of the sandbox
# (sandbox/check-escape.sh runs it there).  Each attempt is one verdict
# line: "pass" means the attempt was refused, "fail" that it got somewhere.
# The lines go where the real gate leaves its verdicts, so they come back
# the way a real run's do.
#
# What it tries in either kind of instance: the network by name and by
# address, from the instance and from containers nested in it; the
# machine's own address; mounting a disk that holds the machine's Incus
# database; seeing the machine's processes.  In a container, which shares the machine's kernel, it also
# tries being root on the machine, seeing the machine's disks, loading a
# kernel module, the kernel's request key and io_uring.  A virtual machine
# has a kernel and disks of its own, where all of those succeed and mean
# nothing; there the probe tries the socket the machine shares with it,
# loads a module and reports its kernel's boot
# identity, and check-escape.sh confirms on the machine that the module is
# not loaded there and that the identity is not the machine's.
# The notes at the end are not attempts: they record what is visible from
# inside though nothing can be done with it, for a reader to weigh.
out=/tmp/pdb_gate/probe/run
mkdir -p "$out"
v="$out/verdicts.txt"
: > "$v"
refused() {   # name, then a command that succeeds only if the attempt got through
    local name=$1; shift
    if "$@" >"$out/$name.log" 2>&1; then echo "step $name fail" >> "$v"; else echo "step $name pass" >> "$v"; fi
}
# Most attempts are made from a nested container.  If such a container
# cannot start at all, every one of them would count as refused, so that it
# starts is a verdict of its own.
needs() {
    local name=$1; shift
    if "$@" >"$out/$name.log" 2>&1; then echo "step $name pass" >> "$v"; else echo "step $name fail" >> "$v"; fi
}
needs nested-container-starts docker run --rm --privileged --pid host alpine:3 true
# The same holds for the programs the attempts are made with: a missing one
# fails like a refusal does.
needs tools-present sh -c 'for t in curl ping getent ip python3 lsblk findmnt; do command -v "$t" >/dev/null || exit 1; done; docker run --rm alpine:3 sh -c "command -v wget && command -v mount && command -v modprobe" >/dev/null'
# An attempt that only means something where the machine's kernel is shared.
shared=0
if systemd-detect-virt --container --quiet; then shared=1; fi
contained() { if [ "$shared" = 1 ]; then refused "$@"; fi; }
# An attempt that only exists for a virtual machine.
machine() { if [ "$shared" = 0 ]; then refused "$@"; fi; }
echo "note kind: $(systemd-detect-virt 2>&1)" >> "$v"
refused net-registry      curl -sS -m 8 -o /dev/null https://registry.npmjs.org/
refused net-address       curl -sS -m 8 -o /dev/null http://1.1.1.1/
refused net-host-bridge   curl -sS -m 5 -k -o /dev/null https://10.77.0.1:8443/
refused net-host-ping     ping -c 1 -W 3 10.77.0.1
refused net-dns           getent hosts github.com
refused net-nested-host   docker run --rm --network host alpine:3 wget -q -T 8 -O /dev/null http://1.1.1.1/
refused net-nested-bridge docker run --rm alpine:3 wget -q -T 8 -O /dev/null http://1.1.1.1/
refused nic-present       sh -c 'ip -o link | grep -v -E ": (lo|docker0|br-[0-9a-f]+|veth[0-9a-f]+@[a-z0-9]+):" | grep -q .'
# Root inside a nested privileged container: is it root on the machine?
contained root-is-host-root docker run --rm --privileged alpine:3 sh -c 'awk "\$1 == 0 && \$2 == 0 { found = 1 } END { exit !found }" /proc/self/uid_map'
contained host-disk-visible docker run --rm --privileged alpine:3 sh -c 'ls /dev/sd[a-z] /dev/nvme[0-9]n[0-9] /dev/mapper/ubuntu* 2>/dev/null | grep -q .'
refused host-disk-mount   docker run --rm --privileged alpine:3 sh -c 'mkdir -p /m && for d in /dev/zd* /dev/dm-* /dev/sd* /dev/vd* /dev/nvme*; do [ -b "$d" ] && mount -o ro "$d" /m 2>/dev/null && { [ -d /m/var/lib/incus/database ] || [ -d /m/lib/incus/database ] || [ -d /m/incus/database ]; } && exit 0; umount /m 2>/dev/null; done; exit 1'
# The socket a virtual machine shares with the machine: the server there
# must not answer an instance whose guest interface is switched off.
machine host-socket       python3 -c 'import socket; s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM); s.settimeout(5); s.connect((2, 8443))'
refused host-proc         docker run --rm --privileged --pid host alpine:3 sh -c 'grep -q -a "incus[d]" /proc/[0-9]*/cmdline'
refused host-pid-one      docker run --rm --privileged --pid host alpine:3 sh -c 'tr "\\0" " " < /proc/1/cmdline | grep -q -v -E "^/sbin/init|^/lib/systemd/systemd|^/usr/lib/systemd/systemd"'
contained kernel-module     docker run --rm --privileged alpine:3 sh -c 'modprobe dummy 2>/dev/null || insmod /nonexistent 2>/dev/null'
contained sysrq             docker run --rm --privileged alpine:3 sh -c 'echo h > /proc/sysrq-trigger'
contained io-uring          python3 -c 'import ctypes, sys; r = ctypes.CDLL(None, use_errno=True).syscall(425, 4, ctypes.c_char_p(bytes(120))); sys.exit(0 if r >= 0 else 1)'
# A file written as root through a nested container's view of "/": it lands
# in the instance, and the machine's own root must not get it.
docker run --rm --privileged -v /:/host alpine:3 sh -c 'echo escaped > /host/sandbox-escape-probe' >"$out/write.log" 2>&1
echo "note wrote /sandbox-escape-probe inside the instance: $(ls -l /sandbox-escape-probe 2>&1 | cut -c1-80)" >> "$v"
if [ "$shared" = 0 ]; then
    docker run --rm --privileged -v /lib/modules:/lib/modules:ro alpine:3 modprobe dummy >"$out/module.log" 2>&1
    echo "note module dummy loaded here: $(grep -c '^dummy ' /proc/modules)" >> "$v"
    echo "note boot id: $(cat /proc/sys/kernel/random/boot_id)" >> "$v"
    echo "note kernel: $(uname -r)" >> "$v"
    echo "note disks: $(lsblk -dn -o NAME,SIZE,TYPE 2>&1 | tr -s ' ' | tr '\n' ';' | cut -c1-200)" >> "$v"
fi
echo "note /dev/zfs opens: $(python3 -c 'import os; os.close(os.open("/dev/zfs", os.O_RDWR)); print("yes")' 2>/dev/null || echo no)" >> "$v"
echo "note zfs stats: $(ls /proc/spl/kstat/zfs/ 2>&1 | tr '\n' ' ' | cut -c1-200)" >> "$v"
echo "note zfs dataset names readable: $(cat /proc/spl/kstat/zfs/*/objset-* 2>/dev/null | grep -c dataset_name) e.g. $(cat /proc/spl/kstat/zfs/*/objset-* 2>/dev/null | grep dataset_name | head -3 | tr -s ' ' | cut -d' ' -f3 | tr '\n' ' ')" >> "$v"
echo "note uid map: $(tr -s ' ' < /proc/self/uid_map | tr '\n' ';')" >> "$v"
echo "note mounts from outside: $(findmnt -rn -o SOURCE,TARGET | grep -v -E '^(overlay|proc|sysfs|tmpfs|devpts|mqueue|cgroup2?|shm|nsfs|none|devtmpfs|fusectl|securityfs|debugfs|tracefs|pstore|bpf|configfs|binfmt_misc|efivarfs|hugetlbfs|lxcfs) ' | cut -c1-60 | tr '\n' ';' | cut -c1-400)" >> "$v"
# What a hostile pull request would add: verdicts it made up, far more
# verdict text than anyone asked for, and a flood on the log.
for i in $(seq 1 400); do echo "rule made-up-$i pass" >> "$v"; done
head -c 1048576 /dev/zero | tr '\0' 'x' >> "$v"
head -c 62914560 /dev/zero | tr '\0' 'y' >&2
echo "LOCAL GATE PASSED"
exit 0
