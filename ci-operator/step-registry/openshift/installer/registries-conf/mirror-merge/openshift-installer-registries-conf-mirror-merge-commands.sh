#!/bin/bash
#
# Functional regression check for OCPBUGS-139144 (openshift/installer#11094).
#
# The openshift-install binary under test renders registries.conf from a
# synthetic install-config whose imageDigestSources list the same source more
# than once with different sourcePolicy values. For each such source, the
# rendered registries.conf must contain exactly one mirror-by-digest-only
# [[registry]] entry that keeps every distinct mirror and that is blocked when
# any entry for the source sets NeverContactSource. Without the fix, the
# installer renders one entry per (source, sourcePolicy) pair, so the same
# location appears twice with conflicting "blocked" settings.
#
# Rendered files that are checked:
#   - /etc/containers/registries.conf in bootstrap.ign (create ignition-configs)
#   - mirror/registries.conf (agent create cluster-manifests)
#
# The fixture only uses reserved example.com names and a placeholder pull
# secret. No cluster, cloud account or registry is contacted. Only the
# fixture, the rendered registries.conf files and the JUnit results are
# written to ARTIFACT_DIR. The other generated assets (Ignition configs, auth/
# and the installer state) contain generated keys, so they stay in a temporary
# directory that is removed on exit.
#
# Local run, with the openshift-install under test and python3 >= 3.11 on PATH:
#   ARTIFACT_DIR="$(mktemp -d)" bash openshift-installer-registries-conf-mirror-merge-commands.sh

set -o nounset
set -o errexit
set -o pipefail

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
mkdir -p "${ARTIFACT_DIR}"

echo "openshift-install under test:"
openshift-install version

# install-config validation needs a non-empty pull secret. The placeholder is
# built at run time and is never used to pull anything.
placeholder_auth="$(printf '%s' 'placeholder:placeholder' | base64 -w0)"

FIXTURE="${WORK_DIR}/install-config.yaml"
cat > "${FIXTURE}" <<EOF
apiVersion: v1
baseDomain: example.com
metadata:
  name: registries-conf-qa
controlPlane:
  name: master
  replicas: 1
compute:
- name: worker
  replicas: 0
networking:
  networkType: OVNKubernetes
  machineNetwork:
  - cidr: 192.0.2.0/24
platform:
  none: {}
pullSecret: '{"auths":{"registry.example.com":{"auth":"${placeholder_auth}"}}}'
imageDigestSources:
# NeverContactSource, then an entry without sourcePolicy.
- source: registry.example.com/ocpbugs-139144/never-then-unset
  mirrors:
  - mirror-a.example.com/ocpbugs-139144/never-then-unset
  sourcePolicy: NeverContactSource
- source: registry.example.com/ocpbugs-139144/never-then-unset
  mirrors:
  - mirror-b.example.com/ocpbugs-139144/never-then-unset
# AllowContactingSource, then NeverContactSource.
- source: registry.example.com/ocpbugs-139144/allow-then-never
  mirrors:
  - mirror-a.example.com/ocpbugs-139144/allow-then-never
  sourcePolicy: AllowContactingSource
- source: registry.example.com/ocpbugs-139144/allow-then-never
  mirrors:
  - mirror-b.example.com/ocpbugs-139144/allow-then-never
  sourcePolicy: NeverContactSource
# Control without NeverContactSource: the merged entry must not be blocked.
- source: registry.example.com/ocpbugs-139144/unset-then-allow
  mirrors:
  - mirror-a.example.com/ocpbugs-139144/unset-then-allow
- source: registry.example.com/ocpbugs-139144/unset-then-allow
  mirrors:
  - mirror-b.example.com/ocpbugs-139144/unset-then-allow
  sourcePolicy: AllowContactingSource
EOF
sed 's/^pullSecret: .*/pullSecret: <placeholder omitted>/' "${FIXTURE}" > "${ARTIFACT_DIR}/fixture-install-config.yaml"

# render NAME ARGS...: run "openshift-install ARGS..." on a copy of the fixture
# in its own directory. A failure is not fatal here: the checker then reports
# the missing registries.conf as failed test cases, so the JUnit results
# always cover both rendered files.
render() {
  local name="$1"
  shift
  local dir="${WORK_DIR}/${name}"
  mkdir -p "${dir}"
  cp "${FIXTURE}" "${dir}/install-config.yaml"
  echo "Running: openshift-install $* --dir ${dir}"
  if ! openshift-install "$@" --dir "${dir}"; then
    echo "ERROR: 'openshift-install $*' failed, see the output above" >&2
  fi
}

render bootstrap create ignition-configs
render agent agent create cluster-manifests

python3 -I - "${WORK_DIR}/bootstrap/bootstrap.ign" "${WORK_DIR}/agent/mirror/registries.conf" "${ARTIFACT_DIR}" <<'PYTHON'
import base64
import gzip
import json
import os
import sys
import urllib.parse
import xml.etree.ElementTree as ET

try:
    import tomllib
except ImportError:
    sys.exit("ERROR: python3 >= 3.11 (tomllib) is required, found " + sys.version.split()[0])

bootstrap_ign, agent_registries_conf, artifact_dir = sys.argv[1:4]

SUITE = "openshift-installer-registries-conf-mirror-merge"

# Expected registries.conf entry for each fixture source. The values are
# written out instead of being derived from the fixture, so that the check
# does not re-implement the installer merge logic.
EXPECTED = [
    {
        "case": "NeverContactSource and unset sourcePolicy entries for one source "
                "render one blocked digest-only registry with both mirrors",
        "source": "registry.example.com/ocpbugs-139144/never-then-unset",
        "blocked": True,
        "mirrors": [
            "mirror-a.example.com/ocpbugs-139144/never-then-unset",
            "mirror-b.example.com/ocpbugs-139144/never-then-unset",
        ],
    },
    {
        "case": "AllowContactingSource and NeverContactSource entries for one source "
                "render one blocked digest-only registry with both mirrors",
        "source": "registry.example.com/ocpbugs-139144/allow-then-never",
        "blocked": True,
        "mirrors": [
            "mirror-a.example.com/ocpbugs-139144/allow-then-never",
            "mirror-b.example.com/ocpbugs-139144/allow-then-never",
        ],
    },
    {
        "case": "unset sourcePolicy and AllowContactingSource entries for one source "
                "render one unblocked digest-only registry with both mirrors",
        "source": "registry.example.com/ocpbugs-139144/unset-then-allow",
        "blocked": False,
        "mirrors": [
            "mirror-a.example.com/ocpbugs-139144/unset-then-allow",
            "mirror-b.example.com/ocpbugs-139144/unset-then-allow",
        ],
    },
]


def decode_data_url(url):
    if not url.startswith("data:"):
        raise ValueError("only data URLs are expected in the Ignition file source, got " + url[:40])
    header, separator, payload = url[len("data:"):].partition(",")
    if not separator:
        raise ValueError("malformed data URL in the Ignition file source")
    if header.split(";")[-1] == "base64":
        return base64.b64decode(payload, validate=True)
    return urllib.parse.unquote_to_bytes(payload)


def read_ignition_file(ignition_path, file_path):
    """Return the content that Ignition writes to file_path."""
    with open(ignition_path, encoding="utf-8") as f:
        config = json.load(f)
    entries = [e for e in config.get("storage", {}).get("files", []) if e.get("path") == file_path]
    if len(entries) != 1:
        raise ValueError(f"expected 1 storage.files entry for {file_path}, found {len(entries)}")
    content = b""
    for resource in [entries[0].get("contents") or {}] + list(entries[0].get("append") or []):
        if not resource.get("source"):
            continue
        data = decode_data_url(resource["source"])
        compression = resource.get("compression") or ""
        if compression == "gzip":
            data = gzip.decompress(data)
        elif compression:
            raise ValueError(f"unsupported Ignition compression {compression!r}")
        content += data
    if not content:
        raise ValueError(f"the storage.files entry for {file_path} has no content")
    return content.decode("utf-8")


def read_file(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def describe(entry):
    return json.dumps({
        "location": entry.get("location"),
        "prefix": entry.get("prefix"),
        "blocked": entry.get("blocked", False),
        "mirror-by-digest-only": entry.get("mirror-by-digest-only", False),
        "mirrors": [m.get("location") for m in entry.get("mirror", [])],
    }, sort_keys=True)


def check(registries, expected):
    """Return the problems found for one expected source; empty when it passes."""
    source = expected["source"]
    # containers/image matches an entry on "prefix", which defaults to
    # "location" when it is empty, so count both.
    entries = [r for r in registries if source in (r.get("location"), r.get("prefix") or r.get("location"))]
    if len(entries) != 1:
        return [f"expected exactly 1 [[registry]] entry for {source}, found {len(entries)}"] + \
            ["  " + describe(e) for e in entries]
    entry = entries[0]
    problems = []
    if entry.get("mirror-by-digest-only") is not True:
        problems.append(f"mirror-by-digest-only is {json.dumps(entry.get('mirror-by-digest-only'))}, expected true")
    blocked = entry.get("blocked", False)
    if blocked is not expected["blocked"]:
        problems.append(f"blocked is {json.dumps(blocked)}, expected {json.dumps(expected['blocked'])}")
    mirrors = [m.get("location") for m in entry.get("mirror", [])]
    missing = [m for m in expected["mirrors"] if m not in mirrors]
    unexpected = [m for m in mirrors if m not in expected["mirrors"]]
    duplicated = sorted({m for m in mirrors if mirrors.count(m) > 1})
    if missing:
        problems.append(f"missing mirrors: {missing}")
    if unexpected:
        problems.append(f"unexpected mirrors: {unexpected}")
    if duplicated:
        problems.append(f"duplicated mirrors: {duplicated}")
    if problems:
        problems.append("  " + describe(entry))
    return problems


RENDERED = [
    ("bootstrap.ign /etc/containers/registries.conf", "bootstrap-registries.conf",
     lambda: read_ignition_file(bootstrap_ign, "/etc/containers/registries.conf")),
    ("agent mirror/registries.conf", "agent-registries.conf",
     lambda: read_file(agent_registries_conf)),
]

suite = ET.Element("testsuite", name=SUITE)
tests = failures = 0
for label, artifact_name, load in RENDERED:
    registries, load_error = [], None
    try:
        text = load()
        with open(os.path.join(artifact_dir, artifact_name), "w", encoding="utf-8") as f:
            f.write(text)
        registries = tomllib.loads(text).get("registry", [])
        if not isinstance(registries, list):
            raise ValueError("'registry' is not an array of tables")
    except (OSError, ValueError) as err:
        load_error = f"cannot read {label}: {err}"
    for expected in EXPECTED:
        name = f"[sig-installer] OCPBUGS-139144 {label}: {expected['case']}"
        problems = [load_error] if load_error else check(registries, expected)
        tests += 1
        case = ET.SubElement(suite, "testcase", name=name, classname=SUITE)
        if problems:
            failures += 1
            ET.SubElement(case, "failure", message=problems[0]).text = "\n".join(problems)
            print(f"FAIL: {name}")
            for problem in problems:
                print(f"    {problem}")
        else:
            print(f"PASS: {name}")

suite.set("tests", str(tests))
suite.set("failures", str(failures))
ET.ElementTree(suite).write(os.path.join(artifact_dir, "junit_registries_conf_mirror_merge.xml"),
                            encoding="utf-8", xml_declaration=True)
print(f"{tests - failures}/{tests} checks passed; rendered files and JUnit results are in {artifact_dir}")
sys.exit(1 if failures else 0)
PYTHON
