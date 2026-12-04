"""Config merge and YAML emission for remote configuration (OPAMP-040..).

`merge_nodes` is the opampsupervisor / confmap merge: maps merge recursively,
every other value (scalars, lists, null) in the override replaces the base
value. `emit_yaml` writes a Node tree back as YAML that `parse_yaml` reads
unchanged (strings that need it are double-quoted; scalars keep the
`${env:...}` text unexpanded so secrets stay out of reported configs)."""

from std.memory import ArcPointer

from mojo_otel.collector.yaml import Node


def merge_nodes(base: Node, over: Node) -> Node:
    if base.kind == Node.MAP and over.kind == Node.MAP:
        var out = base.copy()
        for i in range(len(over.keys)):
            var k = over.keys[i]
            var j = out.find(k)
            if j < 0:
                out.put(k, over.at(i))
            else:
                out.items[j] = ArcPointer(merge_nodes(out.at(j), over.at(i)))
        return out^
    return over.copy()


def _needs_quote(s: String) -> Bool:
    var b = s.as_bytes()
    var n = len(b)
    if n == 0:
        return True
    var c0 = b[0]
    if c0 == 32 or b[n - 1] == 32 or b[n - 1] == 58:
        return True
    # indicators that start a YAML token
    for ind in String("[]{},#&*!|>'\"%@`?:").as_bytes():
        if c0 == ind:
            return True
    if c0 == 45 and (n == 1 or b[1] == 32):
        return True
    var i = 0
    while i < n:
        var c = b[i]
        if c < 32 or c == 127:
            return True
        if c == 58 and i + 1 < n and b[i + 1] == 32:
            return True
        if c == 32 and i + 1 < n and b[i + 1] == 35:
            return True
        i += 1
    return False


def _dq(s: String) -> String:
    var out = List[UInt8]()
    out.append(34)
    for c in s.as_bytes():
        if c == 34 or c == 92:
            out.append(92)
            out.append(c)
        elif c == 10:
            out.append(92)
            out.append(110)
        elif c == 9:
            out.append(92)
            out.append(116)
        elif c == 13:
            out.append(92)
            out.append(114)
        else:
            out.append(c)
    out.append(34)
    return String(from_utf8_lossy=Span(out))


def _scalar(n: Node) -> String:
    if n.quoted or _needs_quote(n.text):
        return _dq(n.text)
    return n.text


def _key(k: String) -> String:
    return _dq(k) if _needs_quote(k) else k


def _pad(n: Int) -> String:
    return String(" ") * n


def _emit_block(n: Node, indent: Int) -> String:
    """Lines of a MAP or SEQ at `indent`, each ending in a newline."""
    var out = String("")
    if n.kind == Node.MAP:
        for i in range(len(n.keys)):
            var c = n.at(i)
            out += _pad(indent) + _key(n.keys[i]) + ":"
            if c.kind == Node.SCALAR:
                out += " " + _scalar(c) + "\n"
            elif c.kind == Node.NULL:
                out += "\n"
            elif len(c.items) == 0:
                out += (" {}" if c.kind == Node.MAP else " []") + "\n"
            else:
                out += "\n" + _emit_block(c, indent + 2)
    else:
        for i in range(len(n.items)):
            var c = n.at(i)
            if c.kind == Node.SCALAR:
                out += _pad(indent) + "- " + _scalar(c) + "\n"
            elif c.kind == Node.NULL:
                out += _pad(indent) + "- null\n"
            elif len(c.items) == 0:
                out += _pad(indent) + ("- {}" if c.kind == Node.MAP else "- []") + "\n"
            else:
                var inner = _emit_block(c, indent + 2)
                out += _pad(indent) + "- " + String(inner[byte = indent + 2 :])
    return out^


def emit_yaml(n: Node) -> String:
    if n.kind == Node.MAP or n.kind == Node.SEQ:
        if len(n.items) == 0:
            return String("{}\n" if n.kind == Node.MAP else "[]\n")
        return _emit_block(n, 0)
    if n.kind == Node.SCALAR:
        return _scalar(n) + "\n"
    return String("")
