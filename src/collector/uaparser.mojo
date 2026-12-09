"""User-agent parsing for the OTTL UserAgent converter: the user_agent_parsers and os_parsers of
uap-core regexes.yaml (the table the real converter's uap-go parser embeds, see
scripts/gen_uaparser.py), applied with uap-go's rules: the first pattern whose family expansion is
non-empty wins; a pattern that matches but expands to an empty family still overwrites the version
fields (as uap-go does). Device parsers are not needed by the converter and are not included."""

from mojo_otel.collector.regex import Regex
from mojo_otel.collector.uaparser_data import ua_regex_records
from mojo_otel.collector.util import from_bytes, split_on, sub


def _is_name_byte(c: UInt8) -> Bool:
    return (
        (c >= 48 and c <= 57)
        or (c >= 65 and c <= 90)
        or (c >= 97 and c <= 122)
        or c == 95
    )


def go_expand(tpl: String, rx: Regex, s: String) -> String:
    """Go regexp.Expand: `$1`, `${1}`, `$name`, `$$`; unknown or unmatched groups are empty.
    """
    var b = tpl.as_bytes()
    var n = len(b)
    var out = List[UInt8]()
    var i = 0
    while i < n:
        if b[i] != 36:
            out.append(b[i])
            i += 1
            continue
        if i + 1 < n and b[i + 1] == 36:
            out.append(36)
            i += 2
            continue
        var j = i + 1
        var braced = False
        if j < n and b[j] == 123:
            braced = True
            j += 1
        var k = j
        while k < n and _is_name_byte(b[k]):
            k += 1
        if k == j or (braced and (k >= n or b[k] != 125)):
            out.append(36)
            i += 1
            continue
        var name = sub(tpl, j, k)
        var numeric = True
        for q in range(j, k):
            if b[q] < 48 or b[q] > 57:
                numeric = False
        var gi = -1
        if numeric:
            if k - j < 9:
                gi = 0
                for q in range(j, k):
                    gi = gi * 10 + Int(b[q] - 48)
            else:
                gi = rx.ngroups + 1
        else:
            for g in range(len(rx.names)):
                if rx.names[g] == name:
                    gi = g
                    break
        if gi >= 0:
            var t = rx.group(s, gi)
            if t:
                for c in t.value().as_bytes():
                    out.append(c)
        i = k + 1 if braced else k
    return from_bytes(out)


def _join_version(parts: List[String]) -> String:
    var v = String("")
    for i in range(len(parts)):
        if parts[i].byte_length() > 0:
            if i > 0:
                v += "."
            v += parts[i]
    return v^


def parse_user_agent(line: String) raises -> List[String]:
    """[ua family, ua version, os family, os version]."""
    var recs = ua_regex_records()
    var ua = List[String]()
    var os = List[String]()
    for _ in range(4):
        ua.append("")
    for _ in range(5):
        os.append("")
    var found_ua = False
    var found_os = False
    for r in range(len(recs)):
        var f = split_on(recs[r], 9)
        var is_ua = f[0] == "U"
        if is_ua and found_ua:
            continue
        if (not is_ua) and found_os:
            continue
        var pat = f[2] if f[1].byte_length() == 0 else "(?" + f[1] + ")" + f[2]
        var rx = Regex(pat)
        if not rx.search(line):
            continue
        var nrep = 4 if is_ua else 5
        for q in range(nrep):
            var tpl = f[3 + q]
            if tpl.byte_length() == 0:
                tpl = "$" + String(1 + q)
            var val = go_expand(tpl, rx, line)
            if is_ua:
                ua[q] = val
            else:
                os[q] = val
        if is_ua and ua[0].byte_length() > 0:
            found_ua = True
        if (not is_ua) and os[0].byte_length() > 0:
            found_os = True
    if not found_ua:
        ua[0] = "Other"
    if not found_os:
        os[0] = "Other"
    var out = List[String]()
    out.append(ua[0])
    out.append(_join_version([ua[1], ua[2], ua[3]]))
    out.append(os[0])
    out.append(_join_version([os[1], os[2], os[3], os[4]]))
    return out^
