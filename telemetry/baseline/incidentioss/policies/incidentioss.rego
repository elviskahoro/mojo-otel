package before_resolution

import rego.v1

# IncidentIOSS custom policies (issue #3 P1), run by `weaver registry check -p`:
# 1. Every signal (span/metric/event) must declare the tenancy attributes
#    incidentioss.installation.id and incidentioss.space.id at some
#    requirement level. Queue signals declare them conditionally_required:
#    a poison message may have no parseable source, hence no scope.
# 2. Metrics must not carry high-cardinality ids (incident id, group key) —
#    they belong on spans/events only.

tenancy_attrs := {"incidentioss.installation.id", "incidentioss.space.id"}

deny contains violation if {
	group := input.groups[_]
	group.type != "attribute_group"
	not group.type == null
	declared := {attr.ref | attr := group.attributes[_]; attr.ref != null}
	missing := tenancy_attrs - declared
	count(missing) > 0
	violation := {
		"id": "missing_tenancy_attributes",
		"type": "semconv_attribute",
		"category": "attribute",
		"group": group.id,
		"attr": concat(", ", sort(missing)),
	}
}

high_cardinality_attrs := {"incidentioss.incident.id", "incidentioss.incident.group_key"}

deny contains violation if {
	group := input.groups[_]
	group.type == "metric"
	attr := group.attributes[_]
	attr.ref in high_cardinality_attrs
	violation := {
		"id": "high_cardinality_metric_attribute",
		"type": "semconv_attribute",
		"category": "attribute",
		"group": group.id,
		"attr": attr.ref,
	}
}
