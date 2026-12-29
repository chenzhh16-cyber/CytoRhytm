"""Read a local FlowJo 10 WSP into a new project, never mutate source files."""
from collections import Counter, defaultdict
from pathlib import Path
import math
import os
import re
from urllib.parse import unquote, urlsplit
from uuid import NAMESPACE_URL, uuid5
import xml.etree.ElementTree as ET

import numpy as np

from .analysis import _matrix
from .desktop import read_keys, source_key, transform_axis
from .fcs import AnalysisError, align, read_sample
from .wsp_scales import parameters


def xml(path):
    if path.suffix.lower() != ".wsp" or path.stat().st_size > 100*1024**2:
        raise AnalysisError("Expected a .wsp file under 100 MB")
    raw = path.read_bytes()
    if b"\0" in raw or re.search(rb"<!\s*(DOCTYPE|ENTITY)",raw,re.I):
        raise AnalysisError("WSP requires UTF-8 XML without DTD or entities")
    root = ET.fromstring(raw)
    for node in root.iter():
        node.tag = node.tag.split("}")[-1]
        node.attrib = {k.split("}")[-1]:v for k,v in node.attrib.items()}
    if root.tag != "Workspace" or root.find("SampleList/Sample") is None:
        raise AnalysisError("No samples in FlowJo workspace")
    return root


def files(folder, nested):
    # Never dereference a network URI or leave the user-selected directory.
    found = defaultdict(list)
    folders = [folder]
    for base in folders:
        try:
            with os.scandir(base) as entries:
                for entry in entries:
                    if (nested and base == folder and not entry.name.startswith(".")
                            and entry.is_dir(follow_symlinks=False)):
                        folders.append(Path(entry.path))
                    elif entry.name.lower().endswith(".fcs") and entry.is_file(follow_symlinks=False):
                        found[entry.name.casefold()].append(Path(entry.path))
        except OSError:
            continue
    return found


def number(text):
    v = float(text)
    if not math.isfinite(v):
        raise ValueError("non-finite value")
    return v


def compensation(sample, source):
    mats = source.findall("spilloverMatrix")
    if not mats:
        return None, "", ""
    if len(mats) != 1 or mats[0].get("spectral","0").lower() not in ("0","false"):
        raise ValueError("multiple or spectral matrices")
    mat = mats[0]
    names = [p.attrib["name"] for p in mat.findall("parameters/parameter")]
    if not names:
        raise ValueError("empty compensation matrix")
    rows = mat.findall("spillover")
    if len(rows) != len(names):
        raise ValueError("matrix dimensions")
    lookup = {}
    for i,row in enumerate(rows):
        coefficients = row.findall("coefficient")
        if len(coefficients) != len(names):
            raise ValueError("matrix dimensions")
        entries = {c.get("parameter",names[j]):number(c.attrib["value"]) for j,c in enumerate(coefficients)}
        lookup[row.get("parameter",names[i])] = [entries[k] for k in names]
    result = dict(detectors=names,matrix=[lookup[n] for n in names])
    _matrix(sample,dict(result,source="explicit"))
    return result,mat.get("prefix","Comp-"),mat.get("suffix","")


def scale_key(el):
    if el.tag == "linear":
        return "linear"
    attrs = {"logicle":["T","W","M","A"], "biex":["maxRange","width","pos","neg"],
             "log":["offset","decades"], "asinh":["T","M","A"], "fasinh":["T","M","A"]}
    if el.tag not in attrs or (el.tag == "biex" and el.get("length","256") != "256"):
        raise ValueError(el.tag)
    kind = "asinh" if el.tag == "fasinh" else el.tag
    key = ":".join(["wsp",kind]+[str(number(el.attrib[k])) for k in attrs[el.tag]])
    parameters(key)
    return key


def time_axis(node, sample, version):
    """Use the time basis of the saved workspace, independently for each FCS."""
    match = re.match(r"^10\.(\d+)(?:\.|$)", version)
    if not match:
        return None
    for axis in node.findall("Transformations/linear"):
        param = axis.find("parameter")
        name = param.get("name", "") if param is not None else ""
        if name.casefold() != "time" or name not in sample.detectors:
            continue
        # FlowJo 10.9 switched priority from acquisition duration to TIMESTEP.
        # An older gain can still be present in a newly saved XML file.
        gain = sample.timestep if int(match[1]) >= 9 else None
        if gain is None and "gain" in axis.attrib:
            gain = number(axis.attrib["gain"])
        if gain is None:
            return None
        if gain <= 0:
            raise ValueError("invalid time gain")
        result = dict(gain=gain)
        if "minRange" in axis.attrib and "maxRange" in axis.attrib:
            lo, hi = (number(axis.attrib[k]) for k in ("minRange", "maxRange"))
            if hi > lo:
                result.update(minimum=lo,maximum=hi)
        return result


def convert(node, sample, prefix, suffix, matrix, warnings, *, clock=None):
    names = sample.detectors
    def detector(raw):
        if raw in names:
            return raw
        name = raw.removeprefix(prefix).removesuffix(suffix)
        if not matrix or name not in matrix["detectors"]:
            raise ValueError("unresolved channel "+raw)
        return name

    scales = dict.fromkeys(names,"linear")
    linear = {}
    unsupported = set()
    for t in node.findall("Transformations/*"):
        param = t.find("parameter")
        if param is None:
            continue
        try:
            name = detector(param.attrib["name"])
        except (ValueError, KeyError):
            continue
        try:
            scales[name] = scale_key(t)
            if t.tag == "linear" and {"minRange","maxRange"} <= t.attrib.keys():
                lo,hi = (number(t.attrib[k]) for k in ("minRange","maxRange"))
                if hi > lo:
                    linear[name] = [lo,hi]
        except (KeyError, ValueError, AnalysisError):
            unsupported.add(name)
            warnings.append(f"{sample.name} · {name} · unsupported transform {t.tag}")
    root = node.find("SampleNode")
    count = Counter((n.get("name") or "").strip().casefold() for n in root.iter("Population"))
    gates, expected, histograms = [], {}, []
    taken = {"all","sample_id","row_index"}

    def visit(parent, parent_name, path):
        for pop in parent.findall("Subpopulations/*"):
            if pop.tag == "Statistic":
                continue
            original = (pop.get("name") or pop.tag).strip()
            title = " / ".join(path+[original])
            label = title if count[original.casefold()] > 1 else original
            if label.startswith(("=","+","-","@")):
                label = "Gate "+label
            alias = label
            index = 1
            while alias.casefold() in taken:
                index += 1
                alias = f"{label} ({index})"
            try:
                if pop.tag != "Population" or len(path) > 128:
                    raise ValueError(pop.tag)
                wrapper = pop.find("Gate")
                if wrapper is None or len(wrapper) != 1:
                    raise ValueError("missing gate definition")
                geom = wrapper[0]
                if geom.get("eventsInside","1").lower() not in ("1","true"):
                    raise ValueError("complement gate")
                dimensions = geom.findall("dimension")
                if len(dimensions) not in (1,2):
                    raise ValueError("unsupported dimensions")
                axes = [detector(d.find("fcs-dimension").attrib["name"]) for d in dimensions]
                if set(axes) & unsupported or len(set(axes)) != len(axes):
                    raise ValueError("unavailable transform or axes")
                if len(axes) == 1:
                    axes.append(next(n for n in names if n != axes[0]))
                x,y = axes
                rule = dict(id=alias,parent=parent_name,x=x,y=y,xScale=scales[x],yScale=scales[y])

                def scaled(j,text):
                    v = transform_axis(np.array([number(text)]),scales[axes[j]])[0]
                    return number(v)
                if geom.tag == "RectangleGate":
                    if (len(dimensions) == 2
                            and all(("min" in d.attrib) != ("max" in d.attrib) for d in dimensions)):
                        x_hi = "min" in dimensions[0].attrib
                        y_hi = "min" in dimensions[1].attrib
                        cx = scaled(0, dimensions[0].attrib["min" if x_hi else "max"])
                        cy = scaled(1, dimensions[1].attrib["min" if y_hi else "max"])
                        region = ("Q2" if x_hi else "Q1") if y_hi else ("Q3" if x_hi else "Q4")
                        group = str(uuid5(NAMESPACE_URL, f"wsp-quad:{parent_name}:{x}:{y}:{cx:.12g}:{cy:.12g}"))
                        rule.update(kind="quadrant", region=region, cuts=[cx, cy], quadrantGroup=group)
                    else:
                        values = []
                        for j,d in enumerate(dimensions):
                            if "min" not in d.attrib or "max" not in d.attrib:
                                raise ValueError("unbounded rectangle")
                            pair = [scaled(j,d.attrib[k]) for k in ("min","max")]
                            if pair[0] >= pair[1]:
                                raise ValueError("invalid limits")
                            values.extend(pair)
                        rule.update(kind="rangeX" if len(values) == 2 else "rectangle",bounds=values)
                        if clock and any(name.casefold() == "time" for name in axes[:len(dimensions)]):
                            rule["wspTimeEdge"] = True
                        if len(values) == 2:
                            histograms.append(alias)
                elif geom.tag == "PolygonGate" and len(dimensions) == 2:
                    vertices = [[scaled(j,c.attrib["value"]) for j,c in enumerate(v.findall("coordinate"))]
                                for v in geom.findall("vertex")]
                    if (len(vertices) < 3 or any(len(v) != 2 for v in vertices)
                            or np.linalg.matrix_rank(np.array(vertices)-vertices[0]) < 2):
                        raise ValueError("invalid polygon")
                    rule.update(kind="polygon",vertices=vertices)
                    # Keep vertices in display space for editing. The worker uses
                    # the saved grid for membership, never the current plot zoom.
                    if "gateResolution" in geom.attrib:
                        resolution = int(geom.attrib["gateResolution"])
                        if not 1 <= resolution <= 65536:
                            raise ValueError("invalid gate resolution")
                        if all((scales[n] == "linear" and n in linear) or
                               scales[n].startswith("wsp:logicle:") for n in axes):
                            rule["wspGrid"] = dict(resolution=resolution,linear={
                                n:linear[n] for n in axes if scales[n] == "linear"})
                        else:
                            warnings.append(f"{sample.name} · {title} · continuous polygon (unsupported grid scale)")
                else:
                    raise ValueError(geom.tag)
                taken.add(alias.casefold())
                gates.append(rule)
                if (pop.get("count") or "").isdigit():
                    expected[alias] = int(pop.get("count"))
            except (AnalysisError, ValueError, KeyError, TypeError, AttributeError, IndexError, StopIteration) as exc:
                warnings.append(f"{sample.name} · {title} · skipped branch ({exc})")
                continue
            visit(pop,alias,path+[original])
    visit(root,"All",[])
    return scales,gates,histograms,expected,linear


def import_workspace(session,path,folder=None, *, progress=None):
    path = path.resolve()
    root = xml(path)
    catalog = files(Path(folder).resolve() if folder else path.parent, bool(folder))
    warnings, missing, loaded = [], [], {}
    previous = session.loaded_samples()
    matrices, ids, counts, strategies, clocks = {}, {}, {}, {}, {}
    sources = root.findall("SampleList/Sample")
    candidates = []
    for source in sources:
        node = source.find("SampleNode")
        dataset = source.find("DataSet")
        if node is None or dataset is None:
            warnings.append("Missing SampleNode or DataSet")
            continue
        uri = unquote(urlsplit(dataset.get("uri","")).path).replace("\\","/")
        filename = uri.split("/")[-1] or node.get("name","")
        paths = catalog.get(filename.casefold(),[])
        if len(paths) != 1:
            missing.append(filename + (" (ambiguous)" if paths else ""))
            continue
        try:
            candidates.append((source, node, dataset, filename, source_key(paths[0])))
        except OSError as exc:
            warnings.append(f"{filename} · skipped sample ({exc})")
    if progress:
        progress("read", 0, len(sources))
    keys = [item[-1] for item in candidates]
    store = session.column_store(keys)
    reader = (lambda path: read_sample(path, workspace=store)) if store else read_sample
    verified = read_keys(keys, previous, reader, progress=progress)
    for source, node, dataset, filename, key in candidates:
        try:
            sample = verified[key]
            if isinstance(sample, AnalysisError):
                raise sample
            if len(sample.channels) < 2:
                raise ValueError("missing second axis")
            if node.get("count","").isdigit() and int(node.get("count")) > 0 and int(node.get("count")) != len(sample.raw):
                raise ValueError("total event count mismatch")
            if loaded:
                align((reference,sample))
            if sample.fingerprint in strategies:
                raise ValueError("duplicate sample")
            matrix,prefix,suffix = compensation(sample,source)
            clock = time_axis(source,sample,root.get("flowJoVersion",""))
            scales,rules,hist,expected,linear = convert(source,sample,prefix,suffix,matrix,warnings,clock=clock)
        except (ValueError,KeyError,TypeError,OSError,AnalysisError) as exc:
            warnings.append(f"{filename} · skipped sample ({exc})")
            continue
        sha = sample.fingerprint
        if matrix:
            matrices[sha] = matrix
        if clock:
            clocks[sha] = clock
        ids[node.get("sampleID",dataset.get("sampleID",""))] = sha
        strategies[sha] = dict(gates=rules,histogramIDs=hist)
        counts[sha] = expected
        if not loaded:
            reference, first_scales, first_limits = sample, scales, linear
        loaded[key] = sample
    del previous, candidates, verified
    response = dict(missing=missing,warnings=warnings,checked=0,differences=[])
    if not loaded:
        return response
    first = strategies[reference.fingerprint]
    separate = {sha:strategy for sha,strategy in strategies.items() if strategy != first}
    channels = reference.detectors
    first_gate = next(iter(first["gates"]),{})
    x = first_gate.get("x", "FSC-A" if "FSC-A" in channels else channels[0])
    y = first_gate.get("y", "SSC-A" if "SSC-A" in channels and x != "SSC-A" else next(n for n in channels if n != x))
    doc = dict(schema=3,paths=[str(key[0]) for key in loaded],fingerprints=[s.fingerprint for s in loaded.values()],
               selected=0,mode="unmixed",focus="All",x=x,y=y,density=True,scales=first_scales,
               gates=first["gates"],histogramGateIDs=first["histogramIDs"])
    # Use explicitly saved linear limits just like the shared scale settings.
    # Time can have a different acquisition basis in each tube.
    limits = {name:pair for name,pair in first_limits.items()
              if name.casefold() != "time" and first_scales[name] == "linear"}
    if limits:
        doc["ranges"] = limits
    if separate:
        doc["tubeGates"] = separate
    if matrices:
        doc["wspMatrices"] = matrices
    if clocks:
        doc["wspTime"] = clocks
    wsp_scales = {k: v for k, v in first_scales.items() if v.startswith("wsp:")}
    if wsp_scales:
        doc["wspScales"] = wsp_scales
    group_map = {}
    for group in root.findall("Groups/GroupNode"):
        members = [ids[r.get("sampleID")] for r in group.iter("SampleRef") if r.get("sampleID") in ids]
        if members and group.get("name"):
            group_map[group.get("name")] = members
    if group_map:
        doc["wspGroups"] = group_map
    if not any(t["gates"] for t in strategies.values()) and root.find("Groups/GroupNode/Subpopulations/Population") is not None:
        warnings.append("Group-only gates have no matching per-sample definitions and were skipped.")
    # Recheck file identities, then use the same immutable samples for gating.
    del root, sources
    session.evaluate(doc, loaded=loaded, progress=progress)
    for i,sample in enumerate(loaded.values()):
        filename, sha = sample.name, sample.fingerprint
        for stat in session.summaries[i]:
            gate = stat["gate_id"]
            saved = counts[sha].get(gate)
            if saved is None:
                continue
            response["checked"] += 1
            if saved != stat["count"]:
                response["differences"].append(f"{filename} · {gate} · WSP {saved} / CytoRhytm {stat['count']}")
    response["document"] = doc
    return response
