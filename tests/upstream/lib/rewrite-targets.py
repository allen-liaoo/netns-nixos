import json
import re
from typing import Any

_netns_maps: dict[str, dict[str, str]] = json.loads(r"""@targets@""")


def _netns_wrap(m: Any) -> None:
    table: dict[str, str] = _netns_maps.get(m.name, {})
    if not table:
        return
    pat = re.compile("|".join(re.escape(k) for k in sorted(table, key=len, reverse=True)))
    orig = m._execute

    def _execute(command: str, *args: Any, **kwargs: Any) -> Any:
        return orig(pat.sub(lambda x: table[x.group(0)], command), *args, **kwargs)

    setattr(m, "_execute", _execute)


for _m in machines:
    _netns_wrap(_m)

