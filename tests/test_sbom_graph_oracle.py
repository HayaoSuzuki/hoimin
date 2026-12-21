from __future__ import annotations

import json
import re
import tomllib
from pathlib import Path
from typing import TypedDict

import pytest
from sbom_fixtures import COMMIT, attach_sboms
from test_release import release_assets

from tools import release, sbom
from tools.ci_selection import object_mapping

ROOT = Path(__file__).resolve().parents[1]


class Component(TypedDict):
    ref: str
    name: str
    version: str
    cargo_identity: bool
    nested: list[str]
    vendor_ok: bool


class Row(TypedDict):
    ref: str
    edges: list[str]


class Graph(TypedDict):
    root: Component
    components: list[Component]
    rows: list[Row]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    graph: Graph
    expected: str


type JsonObject = dict[str, object]


def graph_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/sbom-graph.jsonl"
    cases = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [pytest.param(case, id=case["id"]) for case in cases]


def component_json(
    component: Component, vendor: JsonObject, *, top_root: bool = False
) -> JsonObject:
    value: JsonObject = {
        "type": "application" if top_root else "library",
        "name": component["name"],
        "version": component["version"],
        "bom-ref": component["ref"],
    }
    if component["name"] == "ruff_python_parser":
        value.update(vendor)
        value["bom-ref"] = component["ref"]
        value["version"] = component["version"]
        if not component["cargo_identity"]:
            del value["purl"]
        if not component["vendor_ok"]:
            value["properties"] = []
    elif component["cargo_identity"]:
        value["purl"] = f"pkg:cargo/{component['name']}@{component['version']}"
    parent = value
    # Only the references of these items participate in this graph check.
    for depth, ref in enumerate(component["nested"]):
        nested: JsonObject = {
            "type": "library",
            "name": f"nested-fixture-{depth}",
            "bom-ref": ref,
        }
        parent["components"] = [nested]
        parent = nested
    return value


def build_document(path: Path, graph: Graph) -> JsonObject:
    document = object_mapping(json.loads(path.read_text(encoding="utf-8")))
    components = document["components"]
    assert isinstance(components, list)
    vendor = next(
        c for c in map(object_mapping, components) if c["name"] == "ruff_python_parser"
    )
    metadata = object_mapping(document["metadata"])
    metadata["component"] = component_json(graph["root"], vendor, top_root=True)
    document["metadata"] = metadata
    document["components"] = [component_json(c, vendor) for c in graph["components"]]
    document["dependencies"] = [
        {"ref": row["ref"], "dependsOn": row["edges"]} for row in graph["rows"]
    ]
    path.write_text(json.dumps(document), encoding="utf-8")
    return document


def diagnostic(expected: str) -> str:
    result, _, member = expected.partition(":")
    return {
        "wrong_root": "wrong SBOM root/version",
        "empty_graph": "empty dependency graph",
        "duplicate_component": "duplicate component reference",
        "missing_identity": "missing component identity",
        "duplicate_row": "duplicate dependency reference",
        "wrong_nodes": "missing dependency node",
        "bad_edge": "duplicate or dangling dependency edge",
        "unreachable": "unreachable component",
        "wrong_member": f"wrong {member} version",
        "wrong_vendor_count": "missing or duplicate vendored parser",
        "bad_vendor": "missing Ruff provenance",
    }[result]


@pytest.mark.parametrize(
    "lockfile", ["Cargo.lock", "fuzz/Cargo.lock", "formal/quint/connect/Cargo.lock"]
)
def test_locked_ruff_crates_match_release_parser(lockfile: str) -> None:
    with (ROOT / lockfile).open("rb") as stream:
        packages = tomllib.load(stream)["package"]

    ruff = [
        (package["name"], package["version"])
        for package in packages
        if package["name"].startswith("ruff_")
    ]

    assert (sbom.PARSER, sbom.RUFF_VERSION) in ruff
    assert {version for _, version in ruff} == {sbom.RUFF_VERSION}


@pytest.mark.parametrize("fixture", graph_cases())
def test_sbom_graph_validation_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    assets = release_assets(tmp_path)
    reports = attach_sboms(assets)
    document = build_document(reports[0], fixture["graph"])
    manifest = tmp_path / "SHA256SUMS"
    previous = b"previous verified release"
    manifest.write_bytes(previous)
    expected = fixture["expected"]
    if expected == "accepted":
        sbom.validate_graph(document, "1.2.3", COMMIT)
        release.checksums(tmp_path, "1.2.3", COMMIT)
        assert len(manifest.read_text().splitlines()) == 12
    else:
        message = diagnostic(expected)
        with pytest.raises(ValueError, match=re.escape(message)):
            sbom.validate_graph(document, "1.2.3", COMMIT)
        if not sbom.schema_validator().is_valid(document):
            message = f"invalid SBOM {reports[0].name}:"
        with pytest.raises(ValueError, match=re.escape(message)):
            release.checksums(tmp_path, "1.2.3", COMMIT)
        assert manifest.read_bytes() == previous
