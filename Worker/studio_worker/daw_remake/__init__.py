"""Standalone, SSD-backed audio-to-DAW remake exports."""


def run_remake(source, *, options=None, ssd=None, emit=lambda _: None, check_cancelled=lambda: None,
               supervise_disk=None, on_publish=None):
    from .pipeline import run_remake as run

    return run(source, options=options, ssd=ssd, emit=emit, check_cancelled=check_cancelled,
               supervise_disk=supervise_disk, on_publish=on_publish)


def result_payload(manifest):
    return {"output_dir": str(manifest.parent), "manifest_path": str(manifest), "artifacts": [
        {"role": "remake_manifest", "path": str(manifest), "media_type": "application/json"},
    ]}


__all__ = ["run_remake"]
