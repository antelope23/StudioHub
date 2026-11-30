"""StudioHub Release 3 vocal alignment entry points."""


def run(request, ctx):
    """Implement the V3 module API for ``auto_aligner``."""
    from .job import run as run_job

    return run_job(request, ctx)


def align_pair(reference, backing, *, options=None, ssd_root=None):
    """Build a WarpMap on the backing file's original sample grid."""
    from .job import align_pair as build_map

    return build_map(reference, backing, options=options, ssd_root=ssd_root)
