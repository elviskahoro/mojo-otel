"""COL-1391: OTTL parity inventory. Keeps docs/ottl-coverage.md honest.

  ottl_inventory.py --refresh   re-read the real function and path lists (needs network: GitHub raw/API)
                                and rewrite tests/pyref/ottl_inventory.json (the committed snapshot)
  ottl_inventory.py --write     regenerate docs/ottl-coverage.md from the snapshot, src/collector/ottl.mojo
                                and tests/pyref/ottl_corpus_stats.json
  ottl_inventory.py --check     (default) fail if the doc is stale or inconsistent: every function the
                                snapshot lists must have a status, and "done" is derived from the source:
                                a function counts as implemented only if ottl.mojo's `_sig`/`_is_editor`
                                know it.

The real lists come from contrib v0.166.0: pkg/ottl/ottlfuncs/func_*.go (name from `ottl.NewFactory`,
arguments from the *Arguments struct), the transformprocessor metric functions (README headings) and
the path tables in pkg/ottl/contexts/ott*/README.md.
"""
import json, os, re, sys, urllib.request

VERSION = "v0.166.0"
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SNAP = os.path.join(ROOT, "tests/pyref/ottl_inventory.json")
STATS = os.path.join(ROOT, "tests/pyref/ottl_corpus_stats.json")
DOC = os.path.join(ROOT, "docs/ottl-coverage.md")
SRC = os.path.join(ROOT, "src/collector/ottl.mojo")
RAW = "https://raw.githubusercontent.com/open-telemetry/opentelemetry-collector-contrib/%s/" % VERSION
API = "https://api.github.com/repos/open-telemetry/opentelemetry-collector-contrib/contents/%s?ref=%s"
CONTEXTS = ["log", "span", "spanevent", "metric", "datapoint", "resource", "scope"]
CTX_DIR = {"log": "ottllog", "span": "ottlspan", "spanevent": "ottlspanevent", "metric": "ottlmetric",
           "datapoint": "ottldatapoint", "resource": "ottlresource", "scope": "ottlscope"}

# ---------------------------------------------------------------- refresh (network)

def _get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "ottl-inventory"})
    return urllib.request.urlopen(req, timeout=30).read().decode()

def refresh():
    funcs = []
    listing = json.loads(_get(API % ("pkg/ottl/ottlfuncs", VERSION)))
    for ent in listing:
        n = ent["name"]
        if not (n.startswith("func_") and n.endswith(".go") and not n.endswith("_test.go")):
            continue
        src = _get(RAW + "pkg/ottl/ottlfuncs/" + n)
        m = re.search(r'ottl\.NewFactory\(\s*"([A-Za-z0-9_]+)"(?:,\s*&(\w+))?', src)
        if not m:
            fallback = {"func_trace_id.go": "TraceID", "func_span_id.go": "SpanID"}.get(n)
            if not fallback:
                continue
            m = re.match(r"(x)(y)?", "x")  # factory name is built from a constant in these two files
            name, args = fallback, ""
        else:
            name, args = m.group(1), m.group(2) or ""
        params = []
        sm = re.search(r"type %s(?:\[[^\]]*\])? struct \{(.*?)\n\}" % re.escape(args), src, re.S)
        if sm:
            for ln in sm.group(1).split("\n"):
                fm = re.match(r"\s*([A-Z]\w*)\s+(.+?)\s*(?://.*)?$", ln)
                if fm:
                    typ = fm.group(2)
                    params.append({"name": fm.group(1), "type": typ, "optional": typ.startswith("ottl.Optional")})
        funcs.append({"name": name, "kind": "editor" if name[0].islower() else "converter", "params": params, "file": n})
    tp = _get(RAW + "processor/transformprocessor/README.md")
    metric = []
    in_funcs = False
    for ln in tp.split("\n"):
        if ln.startswith("## Supported functions"):
            in_funcs = True
        elif ln.startswith("## ") and in_funcs:
            in_funcs = False
        elif in_funcs and ln.startswith("### "):
            metric.append(ln[4:].strip())
    paths = {}
    for ctx, d in CTX_DIR.items():
        md = _get(RAW + "pkg/ottl/contexts/%s/README.md" % d)
        rows = []
        for ln in md.split("\n"):
            m = re.match(r"^\|\s*([a-z_][^|]*?)\s*\|\s*(.*?)\s*\|\s*(.*?)\s*\|\s*$", ln)
            if m and m.group(1) not in ("path", "Enum Symbol"):
                rows.append({"path": m.group(1).replace("\\", ""), "type": m.group(3)})
        paths[ctx] = rows
    snap = {"version": VERSION, "functions": sorted(funcs, key=lambda f: f["name"].lower()), "metric_functions": metric, "paths": paths}
    json.dump(snap, open(SNAP, "w"), indent=1, sort_keys=True)
    print("snapshot: %d functions, %d metric functions, %d paths" % (len(funcs), len(metric), sum(len(v) for v in paths.values())))

# ---------------------------------------------------------------- what the source implements

def implemented():
    src = open(SRC).read()
    def body(start, end):
        a = src.index(start)
        return src[a:src.index(end, a)]
    names = set()
    for fn, nxt in (("def _sig(", "def _rx_arg("), ("def _is_editor(", "def _is_metric_editor("), ("def _is_metric_editor(", "def _pname(")):
        try:
            b = body(fn, nxt)
        except ValueError:
            continue
        names |= set(re.findall(r'name == "([A-Za-z0-9_]+)"', b))
    vp = body("def _valid_path(", "# ----")
    sections, cur = {}, None
    for ln in vp.split("\n"):
        m = re.search(r"# ctx:(\w+)", ln)
        if m:
            cur = m.group(1)
            sections[cur] = set()
        elif cur:
            sections[cur] |= set(re.findall(r'j == "([a-z_.]+)"', ln))
    opaque = set(re.findall(r'j == "([a-z_.]+)"', body("def _is_opaque_dp(", "def _ts_get(")))
    return names, sections, opaque

# ---------------------------------------------------------------- status data

NOT_PLANNED = {
    "ProfileID": "profiles signal is not supported",
    "ExtractGrokPatterns": "needs a grok pattern library",
}
PRIORITY = {  # missing functions: P1 = common in real configs, P2 = useful, P3 = rare
    "Time": "P2", "FormatTime": "P2", "TruncateTime": "P2", "URL": "P2", "ParseCSV": "P2", "IsInCIDR": "P2",
    "ParseSeverity": "P2", "SHA512": "P3", "Hex": "P3", "Murmur3Hash": "P3", "Murmur3Hash128": "P3", "XXH3": "P3",
    "XXH128": "P3", "UUID": "P3", "UUIDv7": "P3", "UserAgent": "P3", "CommunityID": "P3", "IsValidLuhn": "P3",
    "ParseXML": "P3", "ParseSimplifiedXML": "P3", "GetXML": "P3", "InsertXML": "P3", "RemoveXML": "P3",
    "ConvertAttributesToElementsXML": "P3", "ConvertTextToElementsXML": "P3", "SliceToMap": "P3",
    "convert_summary_count_val_to_sum": "P2", "convert_summary_sum_val_to_sum": "P2",
    "convert_summary_quantile_val_to_gauge": "P2", "aggregate_on_attributes": "P2",
    "aggregate_on_attribute_value": "P3", "convert_exponential_histogram_to_histogram": "P2",
    "extract_avg_metric": "P3", "extract_percentile_metric": "P3", "merge_histogram_buckets": "P3",
    "ParseCEF": "P3", "ParseCLF": "P3", "ParseELF": "P3", "ParseLEEF": "P3", "set_semconv_span_name": "P3",
}
NOTES = {
    "ParseXML": "own tokenizer modelled on Go encoding/xml (strict mode; only UTF-8 documents; text is trimmed with ASCII whitespace); see the XML section below",
    "ParseSimplifiedXML": "xmlquery tree builder port; see the XML section below",
    "GetXML": "XPath 1.0 subset (antchfx/xpath semantics); see the XML section below",
    "InsertXML": "XPath subset; the argument names are x_path and sub_document; see the XML section below",
    "RemoveXML": "XPath subset; namespaced attributes are not removed (as the real function); see the XML section below",
    "ConvertAttributesToElementsXML": "XPath subset; see the XML section below",
    "ConvertTextToElementsXML": "XPath subset; see the XML section below",
    "set_semconv_span_name": "span context only; no lookup table is involved: the real function is a set of rules over the semconv v1.43 attribute names (http, rpc, db, messaging), ported as is; semconv versions 1.37.0 to 1.43.0 are accepted",
    "UserAgent": "uap-core user-agent and OS regexes as embedded by the real uap-go parser (scripts/gen_uaparser.py, no device parsers); see the UserAgent section below",
    "XXH3": "hex of the big-endian 64-bit hash (seed 0, default secret); checked against the real collector for lengths 0 to 3000",
    "XXH128": "hex of the big-endian 128-bit hash (high word first); checked as XXH3",
    "CommunityID": "Community ID v1 (SHA-1, base64); protocols ICMP TCP UDP RSVP ICMP6 SCTP; IPv4-mapped IPv6 addresses count as IPv4; argument names are source_i_p and destination_i_p as in the real function",
    "ParseCEF": "log context only; whitespace trimming is ASCII only (real: Unicode)",
    "ParseCLF": "log context only; format must be the literal \"clf\" or \"combined\"",
    "ParseELF": "log context only; warnings for short or long data lines are not logged",
    "ParseLEEF": "log context only; LEEF 1.0 and 2.0",
    "convert_exponential_histogram_to_histogram": "ports pkg/expohisto/conversion and the mapping tables; the `random` distribution is random in the real function too, so it is checked only where every bucket falls in one explicit bucket; bounds must be non-negative float literals (as the real parser accepts)",
    "merge_histogram_buckets": "datapoint context; both methods (`remove_explicit_bound`, `limit_buckets`)",
    "extract_percentile_metric": "linear interpolation for explicit buckets, logarithmic for exponential ones; floats are compared with a 1e-9 relative tolerance (the real value uses Go math.Log2/Exp2)",
    "set": "all contexts; `nil` rules as the real processor",
    "Substring": "byte based; the optional fourth argument of newer docs is not accepted",
    "Concat": "nil elements print as `<nil>`",
    "ParseJSON": "map key order is insertion order here, random in the real collector",
    "Format": "Go fmt verbs `%s %v %d %f %t %x %q %%` with flags `- 0 +`, width and precision; bad verbs print `%!d(type=value)`",
    "Duration": "returns an int of nanoseconds (the real value is a time.Duration and cannot be stored in an attribute)",
    "Now": "returns Unix nanoseconds as an int (real: time.Time)",
    "Sort": "numbers sort before strings before bools; `order` must be asc or desc",
    "ToKeyValueString": "values quoted when they contain a delimiter",
    "ParseKeyValue": "quotes and escapes as parseutils.SplitString",
    "IsMatch": "maps and lists are matched as their JSON text",
    "ExtractPatterns": "no match returns nil (not an error)",
    "append": "a list value is an error (as the real one)",
    "convert_gauge_to_sum": "metric context",
    "copy_metric": "the copy is appended after the group's metrics and is visited by later statements, as in the real processor",
    "extract_sum_metric": "histogram, exponential histogram and summary inputs; the new metric is visited by later statements",
    "extract_count_metric": "unit of the new metric is `1`",
    "scale_metric": "gauge and sum only (the real function also scales histograms)",
    "Time": "ctime-like layouts as the README; `location` and `locale` arguments are not supported; unknown zone abbreviations are UTC; a layout without month and day is an error, a missing year is the current year",
    "FormatTime": "always UTC; the real `%L %f %s` print nines whatever the value and are copied; a layout may hold one fractional-second directive",
    "TruncateTime": "durations that are not a whole number of seconds must be under 3s",
    "replace_pattern": "`function=` takes the name of a one-argument converter (hashes, case converters); `replacement_format` is a Go format applied to its result",
    "Murmur3Hash": "hex of the little-endian 32-bit hash (seed 0), checked against the real collector",
    "Murmur3Hash128": "hex of the little-endian 128-bit x64 hash (seed 0), checked against the real collector",
    "SliceToMap": "the target must come from a path or converter; a literal list is a startup error, as in the real parser",
    "TraceID": "returns bytes (real: a TraceID value that cannot be stored in an attribute)",
    "SpanID": "returns bytes",
}
PATH_SLICE = "slice-valued: Len, IsEmpty, IsList work; storing it in an attribute stores nil; no element access (as the real one); bucket and bound lists are writable"

def norm_path(p):
    p = re.sub(r'\[""\]$|\[\]$', "", p)
    return p

def path_status(ctx, path, sections, opaque):
    p = norm_path(path)
    if p.startswith("otelcol"):
        return "not-planned", "collector-internal context (ottlotelcol)"
    if p.endswith(".*"):
        return "done", "all fields of that context (listed under it)"
    if p.endswith(".cache"):
        return "done", ""
    if p in ("resource", "instrumentation_scope", "span", "metric", "scope"):
        return "done", "whole-object path; use its fields"
    for prefix, sec in (("resource.", "resource"), ("instrumentation_scope.", "scope"), ("scope.", "scope")):
        if p.startswith(prefix):
            f = p[len(prefix):]
            return ("done", "") if f in sections.get(sec, set()) else ("missing", "")
    if ctx == "datapoint" and p.startswith("metric."):
        f = p[len("metric."):]
        return ("done", "") if f in sections.get("metric", set()) else ("missing", "")
    if ctx == "spanevent" and p.startswith("span."):
        f = p[len("span."):]
        return ("done", "") if f in sections.get("span", set()) else ("missing", "")
    prefix = ctx + "."
    if p.startswith(prefix):
        f = p[len(prefix):]
        sec = {"resource": "resource", "scope": "scope"}.get(ctx, ctx)
        if f in sections.get(sec, set()):
            return "done", ""
        if f in opaque or f in ("events", "links", "status", "data_points"):
            return "done", PATH_SLICE
        return "missing", ""
    return "missing", ""

# ---------------------------------------------------------------- doc

def build():
    snap = json.load(open(SNAP))
    names, sections, opaque = implemented()
    stats = json.load(open(STATS)) if os.path.exists(STATS) else {}
    L = []
    rows = []
    for f in snap["functions"]:
        rows.append((f["name"], f["kind"], f["params"]))
    for m in snap["metric_functions"]:
        if m[0].islower() and "_" in m:
            rows.append((m, "editor (processor)", []))
        else:
            rows.append((m, "converter (processor)", []))
    # status
    out = []
    for name, kind, params in rows:
        if name in names:
            st = "done"
        elif name in NOT_PLANNED:
            st = "not-planned"
        else:
            st = "missing"
        out.append((name, kind, params, st))
    tot = len(out)
    done = sum(1 for o in out if o[3] == "done")
    L.append("# OTTL coverage vs the contrib transform processor (%s)" % snap["version"])
    L.append("")
    L.append("Generated by `tests/pyref/ottl_inventory.py --write`; `--check` (run by the COL-1391 test) fails when this file")
    L.append("is stale. The real lists come from the contrib source (snapshot: `tests/pyref/ottl_inventory.json`, refreshed")
    L.append("with `--refresh`). A function is \"done\" only if `src/collector/ottl.mojo` knows it; behaviour is measured by")
    L.append("the differential corpus (`tests/pyref/ottl_diff.py`, `tests/pyref/ottl_corpus/*.yaml`), which runs every entry")
    L.append("through the real collector and mojo-otelcol and compares the exported JSON and the startup accept/reject decision.")
    L.append("")
    L.append("## Summary")
    L.append("")
    L.append("| | count |")
    L.append("|---|---|")
    L.append("| functions in the real processor (editors and converters, incl. metric functions) | %d |" % tot)
    L.append("| implemented here | %d |" % done)
    L.append("| missing | %d |" % sum(1 for o in out if o[3] == "missing"))
    L.append("| not planned | %d |" % sum(1 for o in out if o[3] == "not-planned"))
    allp = [(c, r) for c in CONTEXTS for r in snap["paths"][c]]
    pst = [path_status(c, r["path"], sections, opaque)[0] for c, r in allp]
    L.append("| context paths (all contexts, as listed in the context READMEs) | %d |" % len(allp))
    L.append("| paths implemented | %d |" % pst.count("done"))
    L.append("| paths accepted but not modelled (partial) | %d |" % pst.count("partial"))
    L.append("| paths missing / not planned | %d / %d |" % (pst.count("missing"), pst.count("not-planned")))
    if stats:
        t = sum(v["total"] for v in stats.values())
        p = sum(v["passed"] for v in stats.values())
        k = sum(v["known_gaps"] for v in stats.values())
        L.append("| differential corpus entries passing (same output / same accept-reject as the real collector) | %d / %d (%.1f%%) |" % (p, t, 100.0 * p / t if t else 0))
        L.append("| of the failures, documented known gaps (`xfail`) | %d |" % k)
    L.append("")
    if stats:
        L.append("### Corpus by file")
        L.append("")
        L.append("| file | entries | passing | known gaps |")
        L.append("|---|---|---|---|")
        for fn in sorted(stats):
            v = stats[fn]
            L.append("| %s | %d | %d | %d |" % (fn, v["total"], v["passed"], v["known_gaps"]))
        L.append("")
    L.append("## Functions")
    L.append("")
    L.append("Priority applies to what is missing: P1 common in real configs, P2 useful, P3 rare.")
    L.append("")
    L.append("| function | kind | status | priority | notes |")
    L.append("|---|---|---|---|---|")
    for name, kind, params, st in out:
        pr = "" if st == "done" else ("-" if st == "not-planned" else PRIORITY.get(name, "P3"))
        note = NOT_PLANNED.get(name, "") if st == "not-planned" else NOTES.get(name, "")
        L.append("| `%s` | %s | %s | %s | %s |" % (name, kind, st, pr, note))
    L.append("")
    L.append("## Context paths")
    L.append("")
    L.append("Paths are listed as in the context READMEs; `[\"\"]` index forms fold into their base path.")
    L.append("`otelcol.*` (the ottlotelcol context) is not planned. Paths shared through `resource.*`,")
    L.append("`instrumentation_scope.*`, `span.*` (spanevent) and `metric.*` (datapoint) use the sets of those contexts.")
    L.append("")
    for c in CONTEXTS:
        seen, lines = set(), []
        for r in snap["paths"][c]:
            p = norm_path(r["path"])
            if p in seen:
                continue
            seen.add(p)
            st, note = path_status(c, r["path"], sections, opaque)
            lines.append("| `%s` | %s | %s |" % (p, st, note))
        d = sum(1 for x in lines if "| done |" in x)
        L.append("### %s context (%d of %d paths done)" % (c, d, len(lines)))
        L.append("")
        L.append("| path | status | notes |")
        L.append("|---|---|---|")
        L += lines
        L.append("")
    L.append("## Intentional differences")
    L.append("")
    L.append("- **Time and duration values are ints (nanoseconds).** `Now()`, `Duration()`, `log.time`, `span.start_time`, ... return")
    L.append("  plain integers, so arithmetic (`Now() - log.time`) and the `Year()`/`UnixNano()` family work, but `set(attr, Duration(...))`")
    L.append("  stores an int where the real processor raises an error (a `time.Time`/`time.Duration` cannot be stored in a pdata map).")
    L.append("- **ID values are bytes.** `span.trace_id`, `TraceID(...)` return bytes; the real values cannot be stored in attributes.")
    L.append("- **UserAgent** uses the same uap-core `user_agent_parsers` and `os_parsers` tables that the real converter embeds (uap-go at")
    L.append("  the commit pinned by contrib v0.166.0; regenerate with `scripts/gen_uaparser.py`), so the output matches the real parser on the")
    L.append("  corpus (about 60 browsers, operating systems, bots and HTTP libraries). What can still differ: the real parser compiles the")
    L.append("  regexes once, ours compiles them per call (about 4 ms per call), and a uap-core update changes both tables. The device")
    L.append("  parsers (device family, brand, model) are not included because the converter does not use them.")
    L.append("- **XML** (ParseXML, ParseSimplifiedXML, GetXML, InsertXML, RemoveXML, ConvertAttributesToElementsXML, ConvertTextToElementsXML)")
    L.append("  is a port of the pieces the real functions use: Go `encoding/xml` (strict mode) for tokens, `xmlquery` v1.5.2 for the tree and")
    L.append("  its serializer, and `antchfx/xpath` v1.3.9 for XPath. XPath covers the 1.0 axes except `namespace`, name tests, `text()`,")
    L.append("  `comment()`, `node()`, predicates, all operators and the core functions plus `ends-with`, `lower-case`, `matches` and `replace`;")
    L.append("  variables, `id()`, `lang()`, `tokenize` and the other XPath 2.0 functions are rejected (`processing-instruction()` compiles and matches nothing)")
    L.append("  at startup (the real library may accept some of them). Documents in an encoding other than UTF-8 are rejected (the real one converts")
    L.append("  through `x/net/html/charset`), names are not checked against the XML name tables for non-ASCII characters, and text is trimmed")
    L.append("  with ASCII whitespace only. Every divergence found by the corpus is listed as an `xfail` entry in `tests/pyref/ottl_corpus/xml.yaml`.")
    L.append("  The real `GetXML` moves each selected node into its result, so an XPath that selects one node twice (for example")
    L.append("  `/a/b/following-sibling::*` with two `b` elements) makes it loop forever and exhaust memory; node-sets are de-duplicated")
    L.append("  here (a union keeps left-then-right order, other results are in document order), so we return a result instead. The corpus avoids those expressions.")
    L.append("- **Map order.** `ParseJSON` keeps insertion order; the real collector's order is random. The corpus compares attribute and")
    L.append("  kvlist entries sorted by key.")
    L.append("- **Regex dialect.** Go RE2 semantics are matched: leftmost-first, lazy quantifiers, `\\\\d \\\\w \\\\s \\\\b` ASCII only, `$` only at the")
    L.append("  end of the text unless `(?m)`, `(?i) (?s) (?m)` flags (also scoped `(?i:...)` and `(?-i)`), POSIX classes and `\\\\p{..}` with")
    L.append("  approximate range tables (L Lu Ll N Nd P Z Zs Han Latin Greek Cyrillic, not the full Unicode database). Case folding covers")
    L.append("  ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic. Backreferences, lookaround and possessive quantifiers are errors, as in RE2.")
    L.append("- **Startup checks.** Statements are checked when the processor is built (unknown functions and paths, argument counts, literal")
    L.append("  `limit`, `flatten` depth, `replace_all_patterns` mode, `append` arguments, boolean conditions, math operands). The real parser also")
    L.append("  type-checks literal arguments (for example `Int(\"2.0\")`, `IsBool(42)`); those entries are listed as known gaps.")
    L.append("- **Slice-valued paths.** `span.events`, `span.links`, `datapoint.exemplars`, `datapoint.quantile_values`, `metric.data_points`")
    L.append("  read as lists of empty values (so `Len`, `IsEmpty`, `IsList` agree with the real processor) and cannot be indexed; `span.status`")
    L.append("  reads as nil. Histogram `bucket_counts` and `explicit_bounds` and the exponential-histogram `scale`, `zero_count` and bucket paths")
    L.append("  read and write real values; storing a bucket list in an attribute stores nil, as the real one does. Writing `span.events`,")
    L.append("  `span.links` or `span.status` is an error in both.")
    L.append("- **Metric editors** run in the metric context only. `copy_metric` and `extract_*` append to the group and are visited by")
    L.append("  later statements, as in the real processor (guard them with `where metric.name == ...`).")
    L.append("- **Time zones and layouts.** `Time()`/`FormatTime()` (strptime and Go layouts) are not implemented.")
    L.append("")
    return "\n".join(L) + "\n"

def main(argv):
    mode = argv[1] if len(argv) > 1 else "--check"
    if mode == "--refresh":
        refresh()
        return 0
    doc = build()
    if mode == "--write":
        open(DOC, "w").write(doc)
        print("wrote", DOC)
        return 0
    if not os.path.exists(DOC) or open(DOC).read() != doc:
        print("docs/ottl-coverage.md is stale: run `python3 tests/pyref/ottl_inventory.py --write`")
        return 1
    names, sections, opaque = implemented()
    snap = json.load(open(SNAP))
    real = {f["name"] for f in snap["functions"]} | set(snap["metric_functions"])
    extra = sorted(n for n in names if n not in real)
    if extra:
        print("implemented functions the snapshot does not list (not real OTTL functions?): %s" % extra)
        return 1
    print("ottl inventory ok: %d implemented of %d" % (len(names & real), len(real)))
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
