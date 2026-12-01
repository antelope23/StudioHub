#!/usr/bin/env python3
"""Generate the release notices from checked-in manifests and attribution."""

import argparse
import json
import re
from pathlib import Path
from urllib.parse import quote, urlparse


ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "Worker/presets"
INVENTORY = ROOT / "docs/third-party/inventory.json"
DESTINATION = ROOT / "THIRD_PARTY_NOTICES.md"


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def checkout(url, revision):
    return f"{url.removesuffix('.git')}/tree/{revision}"


def dependencies(inventory):
    lockfile = ROOT / "StudioHub.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    for pin in read_json(lockfile)["pins"]:
        attribution = inventory["swift_packages"][pin["identity"]]
        revision = pin["state"]["revision"]
        if revision != attribution["revision"]:
            raise ValueError(f"Refresh attribution for {pin['identity']} at {revision}")
        yield dict(attribution, artifact="Swift package", version=f"{pin['state']['version']} ({revision})",
                   source=checkout(pin["location"], revision), group="bundled")

    requirements = set()
    for name in ("requirements.txt", "requirements-v3.txt"):
        for raw in (ROOT / "Worker" / name).read_text(encoding="utf-8").splitlines():
            requirement = raw.split(" #", 1)[0].strip()
            if requirement and not requirement.startswith(("#", "-r ")):
                requirements.add(requirement)
    for requirement in sorted(requirements):
        name, tail = re.fullmatch(r"([\w.-]+)(?:\[[^]]+\])?\s*(.*)", requirement).groups()
        attribution = inventory["python_packages"][name.lower()]
        artifact = "Python distribution"
        sha256 = None
        if tail.startswith("@ git+"):
            url, revision = tail.removeprefix("@ git+").rsplit("@", 1)
            source = checkout(url, revision)
            license_source = source.replace("/tree/", "/blob/") + "/LICENSE"
            if attribution.get("revision", revision) != revision:
                raise ValueError(f"Refresh attribution for {name} at {revision}")
        elif tail.startswith("@ https://"):
            source = tail.removeprefix("@ ")
            url = urlparse(source)
            artifact = Path(url.path).name
            if not artifact.endswith(".whl") or not re.fullmatch(r"sha256=[a-f0-9]{64}", url.fragment):
                raise ValueError(f"Expected a hash-pinned wheel for {name}")
            revision = artifact.split("-")[1]
            sha256 = url.fragment.removeprefix("sha256=")
            license_source = f"https://pypi.org/project/{name}/{revision}/#meta"
        else:
            revision = tail.removeprefix("==") or "Resolved by the installer"
            pypi_version = f"{revision}/" if tail.startswith("==") else ""
            source = attribution["source"]
            license_source = f"https://pypi.org/project/{name}/{pypi_version}#meta"
        yield dict(attribution, component=attribution.get("component", name), artifact=artifact,
                   version=revision, source=source, sha256=sha256,
                   license_source=attribution.get("license_source", license_source), group="runtime")


def download_revision(url):
    parts = urlparse(url).path.split("/")
    if "/resolve/" in url:
        return parts[parts.index("resolve") + 1]
    if "/releases/download/" in url:
        return parts[parts.index("download") + 1]
    if url.startswith("https://raw.githubusercontent.com/"):
        return parts[3]
    raise ValueError(f"No pinned revision in {url}")


def separation_assets(inventory):
    legacy = read_json(CATALOG / "models.json")
    rescue = read_json(CATALOG / "models_suno_rescue.json")
    for section in ({"tempo": legacy["tempo"], **legacy["models"]}, rescue["models"]):
        for model_id, model in section.items():
            attribution = inventory["model_attribution"][model_id]
            license_id = model.get("license", attribution.get("license", "LicenseRef-Unpublished"))
            license_source = attribution.get("license_source", model.get("license_source", ""))
            for role in ("config", "weights"):
                info = model[role]
                url = info["url"]
                yield dict(attribution, component=model.get("name", "Harmonix tempo and structure"),
                           artifact=urlparse(url).path.split("/")[-1], source=url.replace("/resolve/", "/blob/"),
                           version=download_revision(url), sha256=info["sha256"], license=license_id,
                           license_source=license_source, group="models")


def creative_assets(inventory):
    catalog = read_json(CATALOG / "models_creative.json")
    cli = catalog["audio_cpp"]
    expected_revision = inventory["audio_cpp"]["revision"]
    if cli["revision"] != expected_revision:
        raise ValueError(f"Refresh optional audio.cpp attribution at {cli['revision']}")
    yield dict(inventory["audio_cpp"], artifact="Optional Metal CLI", version=cli["revision"],
               source=checkout(cli["url"], cli["revision"]), license=cli["license"],
               license_source=cli["license_source"], group="runtime")
    for model_id, model in catalog["models"].items():
        attribution = inventory["creative_attribution"][model_id]
        repository = f"https://huggingface.co/{model['repo_id']}"
        revision = model["revision"]
        for filename in set(model.get("files", [])) | model["weights"].keys():
            yield dict(attribution, version=revision, artifact=filename,
                       source=f"{repository}/blob/{revision}/{quote(filename)}", license=model["license"],
                       license_source=model["license_source"], sha256=model["weights"].get(filename), group="models")


def voice_and_matcher_assets(inventory):
    voice_lab = read_json(CATALOG / "models_voice_lab.json")
    for model_id, model in voice_lab["models"].items():
        metadata = inventory["voice_profiles"][model_id]
        yield dict(metadata, artifact="Built-in stages and optional profile overrides", version="See the Voice Lab asset catalog",
                   source=model.get("weights_source", model["source"]), license=model["license"], group="models")

    afx = read_json(ROOT / "Worker/studio_worker/mix_matcher/afx-rep.manifest.json")
    yield dict(inventory["afx_rep"], artifact=afx["artifact"], version=afx["revision"], source=afx["source"],
               sha256=afx["sha256"], license=afx["license"], license_source=afx["license_source"], group="models")


def cell(value):
    return value.replace("|", r"\|").replace("\n", " ")


def entry_line(entry):
    artifact = f"[{entry['artifact']}]({entry['source']})"
    if entry.get("sha256"):
        artifact += f"<br>SHA-256 `{entry['sha256']}`"
    license_id = entry["license"]
    if entry.get("license_source"):
        license_id = f"[{license_id}]({entry['license_source']})"
    return "| " + " | ".join(map(cell, (
        entry["component"], artifact, entry["version"], entry["holder"], license_id, entry.get("attribution", ""),
    ))) + " |"


def notice_text(notice):
    source, _, heading = notice.partition("#")
    content = (ROOT / source).read_text(encoding="utf-8")
    if heading:
        content = content.split(f"## {heading}\n", 1)[1].split("```text\n", 1)[1].split("```", 1)[0]
    return "\n".join(line.rstrip() for line in content.strip("\n").splitlines())


def generate():
    inventory = read_json(INVENTORY)
    entries = sorted([
        *inventory["components"], *dependencies(inventory), *separation_assets(inventory),
        *creative_assets(inventory), *voice_and_matcher_assets(inventory),
    ], key=lambda entry: (entry["component"].casefold(), entry["artifact"].casefold(), entry["artifact"]))
    lines = [
        "# Third-party notices",
        "",
        "StudioHub Release 3. Generated by `python3 Scripts/generate_third_party_notices.py` from the Swift package lock,",
        "Worker requirements and model manifests, and the checked-in [attribution inventory](docs/third-party/inventory.json).",
        "",
        "The app and its Audio Units ship the native and adapted components listed below. The setup scripts provision",
        "runtime distributions on the external SSD. The model catalogs describe downloadable or locally installed assets.",
        "Voice Lab's built-in stages use the pinned [SSD assets](Worker/presets/voice_lab_assets.json).",
        "An installed profile records its exact files, SHA-256 values and terms. Wheel-specific and transitive license",
        "texts are supplied with the installed distributions. An attributed publisher identifies a source when the",
        "release does not name a separate copyright holder. `LicenseRef-Unpublished` records unverified or unpublished terms.",
        "",
    ]
    for group, title in (("bundled", "Bundled and adapted components"), ("runtime", "SSD runtime dependencies"),
                         ("models", "Model assets and optional profiles")):
        lines.extend([f"## {title}", "", "| Component | Artifact and source | Version or revision | Rights holder or publisher | License | Attribution |",
                      "| --- | --- | --- | --- | --- | --- |"])
        lines.extend(entry_line(entry) for entry in entries if entry["group"] == group)
        lines.append("")
    lines.extend(["## Copyright and notice texts", ""])
    seen = set()
    for entry in entries:
        for notice in entry.get("notices", []):
            if notice in seen:
                continue
            seen.add(notice)
            local_path, _, _ = notice.partition("#")
            lines.extend([f"### {entry['component']} · {Path(local_path).name}", "", f"[Checked-in text]({quote(local_path)})", "",
                          "```text", notice_text(notice), "```", ""])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="compare to the checked-in notices without writing")
    arguments = parser.parse_args()
    content = generate().encode("utf-8")
    if arguments.check:
        if not DESTINATION.is_file() or DESTINATION.read_bytes() != content:
            parser.exit(1, "THIRD_PARTY_NOTICES.md needs regeneration.\n")
    else:
        DESTINATION.write_bytes(content)


if __name__ == "__main__":
    main()
