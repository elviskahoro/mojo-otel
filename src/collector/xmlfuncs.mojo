"""The OTTL XML converters (contrib v0.166.0 pkg/ottl/ottlfuncs/func_*_xml.go), on top of xmlq.mojo and
xpath.mojo."""

from std.memory import ArcPointer

from mojo_otel.collector.util import find_at, from_bytes, sub
from mojo_otel.collector.xmlq import (
    Decoder,
    K_CDATA,
    K_CHARDATA,
    K_END,
    K_EOF,
    K_START,
    T_CDATA,
    T_COMMENT,
    T_DECL,
    T_DOC,
    T_ELEM,
    T_TEXT,
    XAttr,
    XTree,
    xml_output,
    XML_OUTPUT_MAX,
    xml_parse_tree,
)
from mojo_otel.collector.xpath import ATTR_BASE, XCtx, XExpr, xpath_compile, xpath_nodes
from mojo_otel.sdk.types import AnyValue

comptime MAX_DEPTH = 10000


def _put_replace(mut m: AnyValue, key: String, v: AnyValue):
    for i in range(len(m.keys)):
        if m.keys[i] == key:
            m.items[i] = ArcPointer(v.copy())
            return
    m.put(key, v)


def _trim(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and (b[lo] == 32 or (b[lo] >= 9 and b[lo] <= 13)):
        lo += 1
    while hi > lo and (b[hi - 1] == 32 or (b[hi - 1] >= 9 and b[hi - 1] <= 13)):
        hi -= 1
    return sub(s, lo, hi)


# ---------------------------------------------------------------- ParseXML


struct _El(Copyable, Movable):
    var tag: String
    var attrs: List[XAttr]
    var text: String
    var children: List[Int]

    def __init__(out self, tag: String):
        self.tag = tag
        self.attrs = List[XAttr]()
        self.text = ""
        self.children = List[Int]()


def _el_to_map(els: List[_El], i: Int) -> AnyValue:
    var m = AnyValue.map()
    m.put("tag", AnyValue(els[i].tag))
    if els[i].text.byte_length() > 0:
        m.put("content", AnyValue(els[i].text))
    if len(els[i].attrs) > 0:
        var am = AnyValue.map()
        for k in range(len(els[i].attrs)):
            _put_replace(am, els[i].attrs[k].local, AnyValue(els[i].attrs[k].value))
        m.put("attributes", am^)
    if len(els[i].children) > 0:
        var arr = AnyValue.array()
        for c in els[i].children:
            arr.append(_el_to_map(els, c))
        m.put("children", arr^)
    return m^


def parse_xml(text: String) raises -> AnyValue:
    var dec = Decoder(text)
    var els = List[_El]()
    var stack = List[Int]()
    var done = False
    while not done:
        var tok = dec.token()
        if tok.kind == K_EOF:
            raise Error("unmarshal xml: EOF")
        if tok.kind == K_START:
            if len(stack) > MAX_DEPTH:
                raise Error("exceeded maximum XML nesting depth of 10000")
            var e = _El(tok.local)
            e.attrs = tok.attrs.copy()
            els.append(e^)
            var idx = len(els) - 1
            if len(stack) > 0:
                els[stack[len(stack) - 1]].children.append(idx)
            stack.append(idx)
            # read the element's content until it closes
            while len(stack) > 0:
                var t2 = dec.token()
                if t2.kind == K_EOF:
                    raise Error("decode next token: EOF")
                if t2.kind == K_START:
                    if len(stack) > MAX_DEPTH:
                        raise Error("exceeded maximum XML nesting depth of 10000")
                    var ce = _El(t2.local)
                    ce.attrs = t2.attrs.copy()
                    els.append(ce^)
                    var ci = len(els) - 1
                    els[stack[len(stack) - 1]].children.append(ci)
                    stack.append(ci)
                elif t2.kind == K_END:
                    _ = stack.pop()
                elif t2.kind == K_CHARDATA or t2.kind == K_CDATA:
                    els[stack[len(stack) - 1]].text += _trim(t2.text)
            done = True
    if dec.input_offset() != len(text.as_bytes()):
        raise Error("trailing bytes after parsing xml")
    return _el_to_map(els, 0)


# ---------------------------------------------------------------- shared tree helpers


def parse_nodes_xml(target: String) raises -> XTree:
    var preserve = len(target.as_bytes()) >= 5 and sub(target, 0, 5) == "<?xml"
    var t = xml_parse_tree(target)
    if (not preserve) and t.first[0] != -1:
        t.remove_from_tree(t.first[0])
    return t^


def _attr_text_node(mut t: XTree, ref_: Int) -> Int:
    var el = ref_ % ATTR_BASE
    var v = t.attrs[el][ref_ // ATTR_BASE - 1].value
    return t.new_node(T_TEXT, v)


# ---------------------------------------------------------------- ParseSimplifiedXML


def _leaf_value(t: XTree, n: Int) -> String:
    var c = t.first[n]
    while c != -1:
        if t.typ[c] == T_ELEM:
            return ""
        c = t.nxt[c]
    c = t.first[n]
    while c != -1:
        if t.typ[c] == T_TEXT or t.typ[c] == T_CDATA:
            return t.data[c]
        c = t.nxt[c]
    return ""


def _simplified(t: XTree, parent: Int, depth: Int) raises -> AnyValue:
    if depth > MAX_DEPTH:
        raise Error("exceeded maximum XML nesting depth of 10000")
    var tags = List[String]()
    var counts = List[Int]()
    var c = t.first[parent]
    while c != -1:
        if t.typ[c] == T_ELEM:
            var at = -1
            for i in range(len(tags)):
                if tags[i] == t.data[c]:
                    at = i
            if at < 0:
                tags.append(t.data[c])
                counts.append(1)
            else:
                counts[at] += 1
        c = t.nxt[c]
    var res = AnyValue.map()
    if len(tags) == 0:
        return res^
    var keys = List[String]()
    var is_slice = List[Bool]()
    var vals = List[AnyValue]()
    var slices = List[List[AnyValue]]()
    c = t.first[parent]
    while c != -1:
        var child = c
        c = t.nxt[c]
        if t.typ[child] != T_ELEM or t.first[child] == -1:
            continue
        var leaf = _leaf_value(t, child)
        var cnt = 0
        for i in range(len(tags)):
            if tags[i] == t.data[child]:
                cnt = counts[i]
        if cnt > 1:
            var ki = -1
            for i in range(len(keys)):
                if keys[i] == t.data[child]:
                    ki = i
            if ki < 0:
                keys.append(t.data[child])
                is_slice.append(True)
                vals.append(AnyValue.empty())
                slices.append(List[AnyValue]())
                ki = len(keys) - 1
            if leaf.byte_length() > 0:
                slices[ki].append(AnyValue(leaf))
                continue
            var cm = _simplified(t, child, depth + 1)
            if len(cm.keys) == 0:
                continue
            slices[ki].append(cm^)
            continue
        if leaf.byte_length() > 0:
            keys.append(t.data[child])
            is_slice.append(False)
            vals.append(AnyValue(leaf))
            slices.append(List[AnyValue]())
            continue
        var cm = _simplified(t, child, depth + 1)
        if len(cm.keys) == 0:
            continue
        keys.append(t.data[child])
        is_slice.append(False)
        vals.append(cm^)
        slices.append(List[AnyValue]())
    for i in range(len(keys)):
        if is_slice[i]:
            var arr = AnyValue.array()
            for x in slices[i]:
                arr.append(x)
            res.put(keys[i], arr^)
        else:
            res.put(keys[i], vals[i])
    return res^


def parse_simplified_xml(text: String) raises -> AnyValue:
    var t = parse_nodes_xml(text)
    return _simplified(t, 0, 0)


# ---------------------------------------------------------------- XPath based functions


def get_xml(target: String, xpath: String) raises -> String:
    if target.byte_length() == 0:
        return ""
    var t = parse_nodes_xml(target)
    var e = xpath_compile(xpath)
    var c = XCtx(t^)
    var nodes = xpath_nodes(e, c)
    var result = c.t.new_node(T_DOC, "")
    for n in nodes:
        if n >= ATTR_BASE:
            var tn = _attr_text_node(c.t, n)
            c.t.add_child(result, tn)
            continue
        var ty = c.t.typ[n]
        if ty == T_ELEM or ty == T_TEXT:
            c.t.add_child(result, n)
        elif ty == T_CDATA:
            var tn = c.t.new_node(T_TEXT, c.t.inner_text(n))
            c.t.add_child(result, tn)
    var res = xml_output(c.t, result)
    if res.byte_length() > XML_OUTPUT_MAX:
        raise Error("GetXML: output exceeds " + String(XML_OUTPUT_MAX) + " bytes")
    return res^


def insert_xml(target: String, xpath: String, sub_doc: String) raises -> String:
    var t = XTree()
    if target.byte_length() == 0:
        _ = t.new_node(T_ELEM, "")
    else:
        t = parse_nodes_xml(target)
    var sd = parse_nodes_xml(sub_doc)
    var e = xpath_compile(xpath)
    # the sub document lives in the same arena so that nodes can be moved
    var base = len(t.typ)
    for i in range(len(sd.typ)):
        _ = t.new_node(sd.typ[i], sd.data[i], sd.level[i])
        t.prefix[base + i] = sd.prefix[i]
        t.ns[base + i] = sd.ns[i]
        t.attrs[base + i] = sd.attrs[i].copy()
        t.inst[base + i] = sd.inst[i]
    for i in range(len(sd.typ)):
        t.parent[base + i] = sd.parent[i] + base if sd.parent[i] != -1 else -1
        t.first[base + i] = sd.first[i] + base if sd.first[i] != -1 else -1
        t.last[base + i] = sd.last[i] + base if sd.last[i] != -1 else -1
        t.nxt[base + i] = sd.nxt[i] + base if sd.nxt[i] != -1 else -1
        t.prv[base + i] = sd.prv[i] + base if sd.prv[i] != -1 else -1
    var c = XCtx(t^)
    var nodes = xpath_nodes(e, c)
    var failed = False
    for n in nodes:
        if n < ATTR_BASE and (c.t.typ[n] == T_ELEM or c.t.typ[n] == T_DOC):
            var cc = c.t.first[base]
            while cc != -1:
                var nxt = c.t.nxt[cc]
                c.t.add_child(n, cc)
                cc = nxt
        else:
            failed = True
    if failed:
        raise Error("InsertXML XPath selected non-element")
    return xml_output(c.t, 0)


def remove_xml(target: String, xpath: String) raises -> String:
    if target.byte_length() == 0:
        return ""
    var t = parse_nodes_xml(target)
    var e = xpath_compile(xpath)
    var c = XCtx(t^)
    var nodes = xpath_nodes(e, c)
    for n in nodes:
        if n >= ATTR_BASE:
            var el = n % ATTR_BASE
            var local = c.t.attrs[el][n // ATTR_BASE - 1].local
            c.t.remove_attr(el, local)
            continue
        var ty = c.t.typ[n]
        if ty == T_ELEM or ty == T_COMMENT or ty == T_CDATA:
            c.t.remove_from_tree(n)
        elif ty == T_TEXT:
            c.t.data[n] = ""
    return xml_output(c.t, 0)


def convert_attributes_to_elements_xml(target: String, xpath: String) raises -> String:
    var t = parse_nodes_xml(target)
    var e = xpath_compile(xpath)
    var c = XCtx(t^)
    var nodes = xpath_nodes(e, c)
    for n in nodes:
        if n < ATTR_BASE:
            continue
        var el = n % ATTR_BASE
        ref a = c.t.attrs[el][n // ATTR_BASE - 1]
        var local = a.local
        var value = a.value
        var ne = c.t.new_node(T_ELEM, local)
        var tn = c.t.new_node(T_TEXT, value)
        c.t.first[ne] = tn
        c.t.add_child(el, ne)
        c.t.remove_attr(el, local)
    return xml_output(c.t, 0)


def _convert_text(mut t: XTree, parent: Int, name: String, depth: Int) raises:
    if depth > MAX_DEPTH:
        raise Error("exceeded maximum XML nesting depth of 10000")
    if t.typ[parent] != T_ELEM and t.typ[parent] != T_DOC:
        return
    if t.first[parent] == -1:
        return
    var values = 0
    var elems = 0
    var child = t.first[parent]
    while child != -1:
        if t.typ[child] == T_ELEM:
            _convert_text(t, child, name, depth + 1)
            elems += 1
        elif t.typ[child] == T_TEXT:
            values += 1
        child = t.nxt[child]
    if values == 0 or elems + values <= 1:
        return
    child = t.first[parent]
    while child != -1:
        if t.typ[child] == T_TEXT:
            var cdata = t.data[child]
            var tn = t.new_node(T_TEXT, cdata)
            t.typ[child] = T_ELEM
            t.data[child] = name
            t.first[child] = tn
            t.last[child] = tn
        child = t.nxt[child]


def convert_text_to_elements_xml(
    target: String, xpath: String, element_name: String
) raises -> String:
    var t = parse_nodes_xml(target)
    var e = xpath_compile(xpath)
    var c = XCtx(t^)
    var nodes = xpath_nodes(e, c)
    for n in nodes:
        if n < ATTR_BASE:
            _convert_text(c.t, n, element_name, 0)
    return xml_output(c.t, 0)
