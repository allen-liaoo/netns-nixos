
# Appended to every VM test, ours and upstream's. systemd breaks an ordering
# cycle by dropping one of its jobs, so some unit silently doesn't start. It
# logs every cycle it finds, at boot and on any later start or stop.
with subtest("systemd found no ordering cycle"):
    for _m in machines:
        if getattr(_m, "booted", True):
            _cycles = _m.succeed("journalctl --no-pager -o cat | grep 'ordering cycle' || true")
            assert not _cycles, f"{_m.name}: systemd found an ordering cycle:\n{_cycles}"
