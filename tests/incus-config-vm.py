import json
import shlex

# Generated config files and the local image live in /etc/incus-test (see
# tests/incus-config-vm.nix). The workload configs are the terranix output of
# the pinned nix-workloads flake input; tests/apply-workload.py turns them into
# incus CLI calls.

CONFIG_DIR = "/etc/incus-test/configs"
APPLIER = "/etc/incus-test/apply-workload.py"
SOURCE_DEVICE = (
    "/dev/serial/by-id/"
    "usb-ITEAD_SONOFF_Zigbee_3.0_USB_Dongle_Plus_V2_20230807100441-if00"
)


def cexec_cmd(instance, command):
    inner = "export PATH=/run/current-system/sw/bin:$PATH; " + command
    return f"incus exec {instance} -- /bin/sh -c {shlex.quote(inner)}"


def cexec(instance, command):
    return machine.succeed(cexec_cmd(instance, command))


def wait_cexec(instance, command):
    machine.wait_until_succeeds(cexec_cmd(instance, command))


def incus_json(path):
    output = machine.succeed(f"incus query {shlex.quote(path)}")
    return json.loads(output) if output.strip() else None


def sh_json(command):
    output = machine.succeed(command)
    return json.loads(output) if output.strip() else None


def assert_eq(actual, expected, what):
    if actual != expected:
        raise AssertionError(f"{what}: expected {expected!r}, got {actual!r}")


def assert_props(actual, expected, what):
    for key, value in expected.items():
        assert_eq(actual.get(key), value, f"{what}.{key}")


machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("incus.service")
machine.wait_for_unit("incus-preseed.service")
machine.wait_until_succeeds("incus profile show default >/dev/null")

# The generated homelab configs put the macvlan eth1 on end0 (the Pi 5 wired
# uplink). The test VM has no such NIC, so provide a dummy parent for the
# macvlan device. No real hardware is needed for the device to be created.
machine.succeed("ip link add end0 type dummy")
machine.succeed("ip link set end0 up")

# Import the tiny NixOS guest rootfs as the local image for throwaway
# instances (generated configs still name images:nixos/26.05; the applier
# substitutes this local image for the two instances it starts).
machine.succeed(
    "incus image import "
    "/etc/incus-test/guest-metadata.tar.xz "
    "/etc/incus-test/guest-rootfs.tar.xz "
    "--alias test-guest"
)

# Stub host char node for the Zigbee coordinator path from the generated
# zigbee2mqtt config. Major/minor 1:3 matches /dev/null; the point is the
# unix-char passthrough path and mode, not real hardware.
machine.succeed("mkdir -p /dev/serial/by-id")
machine.succeed(f"mknod {SOURCE_DEVICE} c 1 3")
machine.succeed(f"chmod 666 {SOURCE_DEVICE}")

# ---------------------------------------------------------------------------
# Host-owned profiles, networks and storage pool from modules/incus.
# ---------------------------------------------------------------------------

profiles = {profile["name"]: profile for profile in sh_json("incus profile list --format json")}
if set(profiles) != {"default", "container", "vm", "vpn", "lan"}:
    raise AssertionError(f"unexpected profiles from preseed: {sorted(profiles)}")

default = profiles["default"]
assert_eq(set(default["devices"]), {"eth0", "root"}, "default profile devices")
assert_eq(default["config"], {}, "default profile config")
assert_props(
    default["devices"]["eth0"],
    {"type": "nic", "network": "incusbr0"},
    "default.eth0",
)
assert_props(
    default["devices"]["root"],
    {"type": "disk", "path": "/", "pool": "default"},
    "default.root",
)

# Test host sets memoryMiB = 1024, cpuCount = 2.
container = profiles["container"]
assert_eq(container["devices"], {}, "container profile devices")
assert_eq(container["config"]["limits.cpu"], "2", "container limits.cpu")
assert_eq(container["config"]["limits.memory"], "512MiB", "container limits.memory")
assert_eq(
    container["config"]["limits.memory.enforce"],
    "hard",
    "container limits.memory.enforce",
)

vm = profiles["vm"]
assert_eq(vm["devices"], {}, "vm profile devices")
assert_eq(vm["config"]["limits.cpu"], "2", "vm limits.cpu")
assert_eq(vm["config"]["limits.memory"], "768MiB", "vm limits.memory")

vpn = profiles["vpn"]
assert_props(
    vpn["devices"]["eth0"],
    {"type": "nic", "network": "incusbr-vpn"},
    "vpn.eth0",
)
lan = profiles["lan"]
assert_props(
    lan["devices"]["eth0"],
    {"type": "nic", "nictype": "macvlan", "parent": "end0"},
    "lan.eth0",
)

# The vpn bridge exists under the name the workload configs reference, with
# the declared subnet and NAT disabled.
vpn_network = incus_json("/1.0/networks/incusbr-vpn")
assert_eq(vpn_network["name"], "incusbr-vpn", "vpn network name")
assert_props(
    vpn_network["config"],
    {
        "ipv4.address": "10.43.0.1/24",
        "ipv4.nat": "false",
        "ipv6.address": "none",
    },
    "incusbr-vpn.config",
)
incusbr0 = incus_json("/1.0/networks/incusbr0")
assert_props(
    incusbr0["config"],
    {
        "ipv4.address": "10.42.0.1/24",
        "ipv4.nat": "true",
        "ipv6.address": "fd42::1/64",
    },
    "incusbr0.config",
)

pool = incus_json("/1.0/storage-pools/default")
assert_eq(pool["driver"], "dir", "default pool driver")
assert_eq(
    pool["config"].get("source"),
    "/var/lib/incus/storage-pools/default",
    "default pool source",
)

# ---------------------------------------------------------------------------
# Profile stacking: default+container+vpn vs default+vm.
# ---------------------------------------------------------------------------

machine.succeed(
    "incus init --empty profile-stack "
    "--profile default --profile container --profile vpn"
)

stack = incus_json("/1.0/instances/profile-stack")
assert_eq(
    stack["expanded_config"]["limits.memory"],
    "512MiB",
    "stacked container limits.memory",
)
assert_eq(
    stack["expanded_config"]["limits.memory.enforce"],
    "hard",
    "stacked container limits.memory.enforce",
)
assert_eq(stack["expanded_config"]["limits.cpu"], "2", "stacked container limits.cpu")
assert_eq(
    stack["expanded_devices"]["eth0"]["network"],
    "incusbr-vpn",
    "vpn overrides default eth0",
)
assert_eq(stack["expanded_devices"]["root"]["path"], "/", "stacked root disk")
assert_eq(stack["expanded_devices"]["root"]["pool"], "default", "stacked root pool")

machine.succeed(
    "incus init --empty vm-stack --profile default --profile vm"
)
vm_stack = incus_json("/1.0/instances/vm-stack")
assert_eq(
    vm_stack["expanded_config"]["limits.memory"],
    "768MiB",
    "stacked vm limits.memory",
)
assert_eq(vm_stack["expanded_config"]["limits.cpu"], "2", "stacked vm limits.cpu")
assert_eq(
    vm_stack["expanded_devices"]["eth0"]["network"],
    "incusbr0",
    "vm stack keeps default eth0",
)

# ---------------------------------------------------------------------------
# Apply every generated homelab workload config. Non-booted instances use
# --empty so the whole contract is validated without copying the rootfs twelve
# times; zigbee2mqtt and mosquitto boot the local image.
# ---------------------------------------------------------------------------

machine.succeed(
    f"python3 {APPLIER} apply-homelab {CONFIG_DIR} zigbee2mqtt,mosquitto"
)
machine.succeed(f"python3 {APPLIER} verify-homelab {CONFIG_DIR}")

# Resource knobs from nix-workloads' inventory.memoryConfig land on the
# instance config (explicit checks; verify-homelab also compares every
# generated key). A workload whose knob is unset omits the key and inherits the
# shared container profile, so check both the present keys and the absent one.
for instance, config_file in [
    ("mosquitto", "mosquitto"),
    ("zigbee2mqtt", "zigbee2mqtt"),
    ("step-ca", "step-ca"),
]:
    generated = sh_json(
        f"jq -c '.resource.incus_instance | to_entries[] | "
        f"select(.value.name == \"{instance}\") | .value.config' "
        f"{CONFIG_DIR}/{config_file}.tf.json"
    )
    memory_keys = [
        key for key in generated if key.startswith("limits.memory")
    ]
    if not memory_keys:
        raise AssertionError(f"{instance}: no generated limits.memory keys")
    actual = incus_json(f"/1.0/instances/{instance}")["config"]
    for key in memory_keys:
        assert_eq(actual.get(key), generated[key], f"{instance} {key}")
    for key in ("limits.memory", "limits.memory.swap", "limits.memory.oom_priority"):
        if key not in generated:
            if key in actual:
                raise AssertionError(f"{instance} unexpectedly set {key}")
assert_eq(
    set(
        key
        for key in sh_json(
            f"jq -c '.resource.incus_instance | to_entries[] | "
            f"select(.value.name == \"mosquitto\") | .value.config' "
            f"{CONFIG_DIR}/mosquitto.tf.json"
        )
        if key.startswith("limits.memory")
    ),
    {"limits.memory", "limits.memory.swap", "limits.memory.oom_priority"},
    "mosquitto generated memory knobs",
)
assert_eq(
    set(
        key
        for key in sh_json(
            f"jq -c '.resource.incus_instance | to_entries[] | "
            f"select(.value.name == \"step-ca\") | .value.config' "
            f"{CONFIG_DIR}/step-ca.tf.json"
        )
        if key.startswith("limits.memory")
    ),
    {"limits.memory.swap", "limits.memory.oom_priority"},
    "step-ca generated memory knobs (limit inherits container profile)",
)

# Snapshot policy keys on generated custom volumes and the stateful instance
# (step-ca) validated when the resources were created; assert a representative
# value from the generated config is actually stored.
expected_schedule = machine.succeed(
    f"jq -r '.resource.incus_storage_volume.zigbee2mqtt_data.config"
    f"[\"snapshots.schedule\"]' {CONFIG_DIR}/zigbee2mqtt.tf.json"
).strip()
assert_eq(
    machine.succeed(
        "incus storage volume get default zigbee2mqtt-data snapshots.schedule"
    ).strip(),
    expected_schedule,
    "zigbee2mqtt-data snapshots.schedule",
)
assert_eq(
    machine.succeed(
        "incus config get step-ca snapshots.schedule"
    ).strip(),
    expected_schedule,
    "step-ca snapshots.schedule",
)

# ---------------------------------------------------------------------------
# Generated zigbee2mqtt: static vpn address, unix-char passthrough,
# ConditionPathExists present, data volume attach + restart persistence.
# ---------------------------------------------------------------------------

machine.succeed("incus start zigbee2mqtt")
wait_cexec("zigbee2mqtt", "systemctl is-active multi-user.target")

assert "10.43.0.17/24" in cexec("zigbee2mqtt", "ip -4 -o addr show dev eth0"), (
    "zigbee2mqtt did not get its generated static vpn address"
)
# The generated instance limit is enforced by the kernel cgroup (the
# container profile's hard-enforce semantics still apply through the override).
expected_memory_mib = int(
    machine.succeed(
        f"jq -r '.resource.incus_instance | to_entries[] | "
        f"select(.value.name == \"zigbee2mqtt\") | "
        f".value.config[\"limits.memory\"]' "
        f"{CONFIG_DIR}/zigbee2mqtt.tf.json"
    ).strip().removesuffix("MiB")
)
assert_eq(
    cexec("zigbee2mqtt", "cat /sys/fs/cgroup/memory.max").strip(),
    str(expected_memory_mib * 1024 * 1024),
    "zigbee2mqtt cgroup memory.max",
)

assert_eq(
    machine.succeed("incus config device get zigbee2mqtt coordinator source").strip(),
    SOURCE_DEVICE,
    "zigbee2mqtt coordinator source",
)
assert_eq(
    machine.succeed("incus config device get zigbee2mqtt coordinator path").strip(),
    "/dev/ttyACM0",
    "zigbee2mqtt coordinator path",
)
assert_eq(
    machine.succeed("incus config device get zigbee2mqtt coordinator mode").strip(),
    "0666",
    "zigbee2mqtt coordinator mode",
)

stat_line = cexec(
    "zigbee2mqtt", "stat -c '%F|%a|%t:%T' /dev/ttyACM0"
).strip()
if not stat_line.startswith("character special file|666|1:3"):
    raise AssertionError(f"unexpected /dev/ttyACM0 stat: {stat_line!r}")
cexec("zigbee2mqtt", "test -c /dev/ttyACM0")
cexec("zigbee2mqtt", "echo probe > /dev/ttyACM0")

# ConditionPathExists=/dev/ttyACM0 is satisfied, so the gated unit runs.
wait_cexec("zigbee2mqtt", "test -f /run/condition-probe.ran")
assert_eq(
    cexec("zigbee2mqtt", "systemctl is-active condition-probe.service").strip(),
    "active",
    "condition-probe.service with device present",
)

# Custom volume mounted at the generated path; snapshot policy present.
cexec("zigbee2mqtt", "mountpoint -q /var/lib/zigbee2mqtt")
cexec("zigbee2mqtt", "sh -c 'echo persist-ok > /var/lib/zigbee2mqtt/marker'")
machine.succeed(
    "incus storage volume snapshot create default zigbee2mqtt-data before-restart"
)
snapshots = sh_json(
    "incus storage volume snapshot list default zigbee2mqtt-data --format json"
)
if not any(snapshot["name"].endswith("/before-restart") for snapshot in snapshots):
    raise AssertionError(f"volume snapshot missing: {snapshots}")

machine.succeed("incus restart zigbee2mqtt --timeout 180")
wait_cexec("zigbee2mqtt", "systemctl is-active multi-user.target")
assert_eq(
    cexec("zigbee2mqtt", "cat /var/lib/zigbee2mqtt/marker").strip(),
    "persist-ok",
    "data volume survives instance restart",
)
wait_cexec("zigbee2mqtt", "test -f /run/condition-probe.ran")
assert_eq(
    cexec("zigbee2mqtt", "stat -c '%F|%a|%t:%T' /dev/ttyACM0").strip(),
    stat_line,
    "unix-char device after restart",
)

# ---------------------------------------------------------------------------
# Generated mosquitto: macvlan eth1, and ConditionPathExists skips when the
# device is absent (no coordinator device on this instance).
# ---------------------------------------------------------------------------

machine.succeed("incus start mosquitto")
wait_cexec("mosquitto", "systemctl is-active multi-user.target")

assert "10.43.0.11/24" in cexec("mosquitto", "ip -4 -o addr show dev eth0"), (
    "mosquitto did not get its generated static vpn address"
)

assert_eq(
    machine.succeed("incus config device get mosquitto eth1 nictype").strip(),
    "macvlan",
    "mosquitto eth1 nictype",
)
assert_eq(
    machine.succeed("incus config device get mosquitto eth1 parent").strip(),
    "end0",
    "mosquitto eth1 parent",
)
eth1 = cexec("mosquitto", "ip -d link show eth1")
if "macvlan" not in eth1 or "link/ether" not in eth1:
    raise AssertionError(f"eth1 is not a macvlan NIC: {eth1!r}")

machine.succeed(cexec_cmd("mosquitto", "test ! -e /run/condition-probe.ran"))
assert_eq(
    cexec(
        "mosquitto",
        "systemctl show -p ActiveState --value condition-probe.service",
    ).strip(),
    "inactive",
    "condition-probe.service with device absent",
)
# An explicit start is skipped too (ConditionPathExists failure is not a job
# failure and must not create the marker).
cexec("mosquitto", "systemctl start condition-probe.service")
machine.succeed(cexec_cmd("mosquitto", "test ! -e /run/condition-probe.ran"))

# ---------------------------------------------------------------------------
# Generated dev edge config carries a proxy device; apply it verbatim to the
# running mosquitto instance and verify real forwarding from host :443 to the
# declared connect target.
# ---------------------------------------------------------------------------

proxy_name = machine.succeed(
    f"python3 {APPLIER} add-proxy {CONFIG_DIR}/edge-dev.tf.json mosquitto"
).strip()
expected_listen = machine.succeed(
    f"jq -r '.resource.incus_instance.edge.device[] | "
    f"select(.type == \"proxy\") | .properties.listen' "
    f"{CONFIG_DIR}/edge-dev.tf.json"
).strip()
expected_connect = machine.succeed(
    f"jq -r '.resource.incus_instance.edge.device[] | "
    f"select(.type == \"proxy\") | .properties.connect' "
    f"{CONFIG_DIR}/edge-dev.tf.json"
).strip()
assert_eq(
    machine.succeed(
        f"incus config device get mosquitto {proxy_name} listen"
    ).strip(),
    expected_listen,
    "mosquitto proxy listen",
)
assert_eq(
    machine.succeed(
        f"incus config device get mosquitto {proxy_name} connect"
    ).strip(),
    expected_connect,
    "mosquitto proxy connect",
)

# The dev config's connect target is in the dev host subnet; give the test
# container that address and the host a route to the vpn bridge so the proxy
# forwarding path is exercised end to end.
if not expected_connect.startswith("tcp:"):
    raise AssertionError(f"unexpected proxy connect: {expected_connect!r}")
target = expected_connect[len("tcp:"):].rsplit(":", 1)[0]
cexec("mosquitto", f"ip addr add {target}/32 dev eth0")
machine.succeed(f"ip route replace {target}/32 dev incusbr-vpn")
cexec(
    "mosquitto",
    "mkdir -p /www && echo proxy-ok > /www/index.html && "
    "busybox httpd -p 443 -h /www",
)
machine.wait_until_succeeds(
    "curl -fsS --noproxy '*' http://127.0.0.1:443/ | grep -qx proxy-ok"
)

# ---------------------------------------------------------------------------
# No test residue inside the VM: delete every applied/throwaway resource.
# ---------------------------------------------------------------------------

machine.succeed(
    f"python3 {APPLIER} cleanup-homelab {CONFIG_DIR} profile-stack,vm-stack"
)
remaining = machine.succeed("incus list --format csv -c n").strip()
if remaining:
    raise AssertionError(f"instances left behind: {remaining!r}")
remaining_volumes = sh_json("incus storage volume list default --format json")
if remaining_volumes:
    raise AssertionError(f"storage volumes left behind: {remaining_volumes!r}")
