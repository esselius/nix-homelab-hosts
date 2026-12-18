#!/usr/bin/env python3
"""Apply and verify nix-workloads' generated terranix configs against incus.

The VM test uses this instead of OpenTofu: the terranix JSON is the generated
workload contract, and turning each resource into `incus` CLI calls checks that
the host daemon accepts the same profiles, devices, limits, volumes and
snapshot policies the workloads apply in production.
"""

import json
import os
import subprocess
import sys


def run(args, check=True):
    result = subprocess.run(args, text=True, capture_output=True)
    if check and result.returncode != 0:
        sys.stderr.write(f"command failed: {' '.join(args)}\n")
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        raise SystemExit(result.returncode)
    return result.stdout.strip()


def incus_json(*args):
    output = run(["incus", *args])
    return json.loads(output) if output else None


def config_files(config_dir):
    files = []
    for name in sorted(os.listdir(config_dir)):
        if not name.endswith(".tf.json"):
            continue
        if name.endswith("-dev.tf.json"):
            continue
        if name == "dns.tf.json":
            continue
        files.append(os.path.join(config_dir, name))
    return files


def load_resources(config_dir):
    volumes = []
    instances = []
    for path in config_files(config_dir):
        with open(path) as handle:
            data = json.load(handle)
        resource = data.get("resource", {})
        for key, spec in sorted(resource.get("incus_storage_volume", {}).items()):
            if "name" in spec:
                volumes.append((os.path.basename(path), key, spec))
        for key, spec in sorted(resource.get("incus_instance", {}).items()):
            if "name" in spec:
                instances.append((os.path.basename(path), key, spec))
    return volumes, instances


def key_values(mapping):
    return [f"{key}={value}" for key, value in sorted(mapping.items())]


def create_volume(spec):
    pool = spec["pool"]
    content_type = spec.get("content_type", "filesystem")
    config = spec.get("config", {})
    run(
        [
            "incus",
            "storage",
            "volume",
            "create",
            pool,
            spec["name"],
            *key_values(config),
            "--type",
            content_type,
        ]
    )


def create_instance(spec, bootable_names, image):
    name = spec["name"]
    if name in bootable_names:
        args = ["incus", "init", image, name]
    else:
        # Non-booted generated instances still validate profiles, config keys
        # and devices without copying the rootfs image for every workload.
        args = ["incus", "init", "--empty", name]

    profiles = spec.get("profiles", [])
    if profiles:
        for profile in profiles:
            args.extend(["--profile", profile])
    else:
        args.append("--no-profiles")
    for key, value in sorted(spec.get("config", {}).items()):
        args.extend(["--config", f"{key}={value}"])
    run(args)

    for device in spec.get("device", []):
        run(
            [
                "incus",
                "config",
                "device",
                "add",
                name,
                device["name"],
                device["type"],
                *key_values(device.get("properties", {})),
            ]
        )


def apply_homelab(config_dir, bootable_csv):
    bootable_names = {name for name in bootable_csv.split(",") if name}
    volumes, instances = load_resources(config_dir)
    for _, _, spec in volumes:
        create_volume(spec)
    for _, _, spec in instances:
        create_instance(spec, bootable_names, "test-guest")


def add_proxy(config_file, instance_name):
    with open(config_file) as handle:
        data = json.load(handle)
    for spec in data.get("resource", {}).get("incus_instance", {}).values():
        for device in spec.get("device", []):
            if device.get("type") == "proxy":
                run(
                    [
                        "incus",
                        "config",
                        "device",
                        "add",
                        instance_name,
                        device["name"],
                        "proxy",
                        *key_values(device.get("properties", {})),
                    ]
                )
                print(device["name"])
                return
    raise SystemExit(f"no proxy device found in {config_file}")


def verify_homelab(config_dir):
    volumes, instances = load_resources(config_dir)
    applied_volumes = {
        volume["name"]: volume
        for volume in incus_json("storage", "volume", "list", "default", "--format", "json")
    }
    for filename, key, spec in volumes:
        name = spec["name"]
        if name not in applied_volumes:
            raise SystemExit(f"{filename}: volume {name} missing from incus")
        actual = applied_volumes[name].get("config", {})
        for config_key, expected in spec.get("config", {}).items():
            if actual.get(config_key) != expected:
                raise SystemExit(
                    f"{filename}: volume {name} {config_key}: "
                    f"expected {expected!r}, got {actual.get(config_key)!r}"
                )

    for filename, key, spec in instances:
        name = spec["name"]
        actual = incus_json("query", f"/1.0/instances/{name}")
        if actual.get("profiles", []) != spec.get("profiles", []):
            raise SystemExit(
                f"{filename}: instance {name} profiles: "
                f"expected {spec.get('profiles', [])!r}, got {actual.get('profiles', [])!r}"
            )
        actual_config = actual.get("config", {})
        for config_key, expected in spec.get("config", {}).items():
            if actual_config.get(config_key) != expected:
                raise SystemExit(
                    f"{filename}: instance {name} {config_key}: "
                    f"expected {expected!r}, got {actual_config.get(config_key)!r}"
                )
        actual_devices = actual.get("devices", {})
        for device in spec.get("device", []):
            device_name = device["name"]
            if device_name not in actual_devices:
                raise SystemExit(f"{filename}: instance {name} missing device {device_name}")
            got = actual_devices[device_name]
            if got.get("type") != device["type"]:
                raise SystemExit(
                    f"{filename}: instance {name} device {device_name} type: "
                    f"expected {device['type']!r}, got {got.get('type')!r}"
                )
            for prop, expected in device.get("properties", {}).items():
                if got.get(prop) != expected:
                    raise SystemExit(
                        f"{filename}: instance {name} device {device_name} {prop}: "
                        f"expected {expected!r}, got {got.get(prop)!r}"
                    )


def cleanup_homelab(config_dir, extra_csv):
    volumes, instances = load_resources(config_dir)
    extra = [name for name in extra_csv.split(",") if name]
    instance_names = [spec["name"] for _, _, spec in instances] + extra
    for name in instance_names:
        run(["incus", "delete", "--force", name], check=False)
    for _, _, spec in volumes:
        snapshots = (
            incus_json(
                "storage",
                "volume",
                "snapshot",
                "list",
                spec["pool"],
                spec["name"],
                "--format",
                "json",
            )
            or []
        )
        for snapshot in snapshots:
            snapshot_name = snapshot["name"].split("/", 1)[-1]
            run(
                [
                    "incus",
                    "storage",
                    "volume",
                    "snapshot",
                    "delete",
                    spec["pool"],
                    spec["name"],
                    snapshot_name,
                ],
                check=False,
            )
        run(
            [
                "incus",
                "storage",
                "volume",
                "delete",
                spec["pool"],
                spec["name"],
            ],
            check=False,
        )


def main():
    if len(sys.argv) < 3:
        raise SystemExit(
            "usage: apply-workload.py "
            "<apply-homelab|verify-homelab|cleanup-homelab|add-proxy> ..."
        )
    command = sys.argv[1]
    if command == "apply-homelab":
        config_dir = sys.argv[2]
        bootable = sys.argv[3] if len(sys.argv) > 3 else ""
        apply_homelab(config_dir, bootable)
    elif command == "verify-homelab":
        verify_homelab(sys.argv[2])
    elif command == "cleanup-homelab":
        config_dir = sys.argv[2]
        extra = sys.argv[3] if len(sys.argv) > 3 else ""
        cleanup_homelab(config_dir, extra)
    elif command == "add-proxy":
        add_proxy(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit(f"unknown command: {command}")


if __name__ == "__main__":
    main()
