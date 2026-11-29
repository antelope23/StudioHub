"""Exercise the worker against the upstream loader and model call shapes."""

import importlib.util
from pathlib import Path
import sys
from types import ModuleType, SimpleNamespace


def stub(name, **attributes):
    module = ModuleType(name)
    vars(module).update(attributes)
    sys.modules[name] = module
    return module


class SingleFold:
    cfg = object()

    # all-in-one-mlx uses this signature for each individual Harmonix fold.
    def __call__(self, samples, output_attentions=None):
        return SimpleNamespace(logits_beat=1, logits_downbeat=2, logits_section=3,
                               logits_function=4, embeddings=5)


class Ensemble:
    def __init__(self, models, parallel=True):
        self.models = models

    def __call__(self, samples, return_embeddings=True):
        results = [model(samples) for model in self.models]
        result = results[0]
        result.embeddings = result.embeddings if return_embeddings else None
        return result


def exercise(worker, model_name, expected_evaluations):
    evaluated = []
    core = stub("mlx.core", eval=lambda *outputs: evaluated.append(outputs), clear_cache=lambda: None)
    nn = stub("mlx.nn", Module=object)
    stub("mlx", core=core, nn=nn)
    loaders = stub("allin1_mlx.models.loaders_mlx", EnsembleMLX=Ensemble)
    models = stub("allin1_mlx.models", loaders_mlx=loaders)
    path = Path("Why? [-100123-1].mp3")

    def expand_paths(paths):
        # The public CLI treats this input as a glob and does not find the file.
        return [] if "?" in str(paths[0]) else paths

    def load_pretrained(model_name=None, **kwargs):
        if model_name == "harmonix-all":
            return loaders.EnsembleMLX([SingleFold() for _ in range(8)])
        return SingleFold()

    analyze = stub("allin1_mlx.analyze", expand_paths=expand_paths,
                   load_pretrained_model_mlx=load_pretrained)
    stub("allin1_mlx", models=models, analyze=analyze)

    def cli():
        # Upstream inference uses the same keyword for both kinds of model.
        model = analyze.load_pretrained_model_mlx(model_name=sys.argv[-1])
        assert model(None, return_embeddings=False).embeddings is None
        assert analyze.expand_paths([Path(sys.argv[1])]) == [path]

    stub("allin1_mlx.cli", main=cli)
    worker.structure(path, ["--model", model_name])
    assert len(evaluated) == expected_evaluations


spec = importlib.util.spec_from_file_location("beat_analysis", sys.argv[1])
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
exercise(worker, "harmonix-fold0", 1)
exercise(worker, "harmonix-all", 8)
