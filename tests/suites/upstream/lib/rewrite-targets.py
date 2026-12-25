# Every top-level name here is private (_netns_*), so it can't collide with
# what the test script defines or imports (the driver's linter rejects a
# redefinition, F811).
import json as _netns_json
import re as _netns_re
from typing import Any as _NetnsAny

# Node name -> { upstream target -> the namespace's target }. harness.nix
# replaces @targets@ with this map as JSON (builtins.toJSON) before the
# script runs. The raw triple-quoted string keeps the JSON's quotes and
# backslashes as written; unit names can't contain """, so it can't end
# early.
_netns_maps: dict[str, dict[str, str]] = _netns_json.loads(r"""@targets@""")


def _netns_wrap(m: _NetnsAny) -> None:
    table: dict[str, str] = _netns_maps.get(m.name, {})
    if not table:
        return
    pat = _netns_re.compile("|".join(_netns_re.escape(k) for k in sorted(table, key=len, reverse=True)))
    orig = m._execute

    def _execute(command: str, *args: _NetnsAny, **kwargs: _NetnsAny) -> _NetnsAny:
        return orig(pat.sub(lambda x: table[x.group(0)], command), *args, **kwargs)

    setattr(m, "_execute", _execute)


for _netns_m in machines:
    _netns_wrap(_netns_m)

