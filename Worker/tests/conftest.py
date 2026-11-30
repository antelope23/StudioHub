import pytest


@pytest.fixture(autouse=True)
def disable_mlx_spectro_cache_persistence(monkeypatch):
    monkeypatch.setenv("SPEC_MLX_AUTOTUNE_PERSIST", "0")
