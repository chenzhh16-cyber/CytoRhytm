"""Numba cache locator used only inside the packaged desktop engine."""
from numba.core.caching import UserWideCacheLocator
from .umap_setup import cache_root


class EngineCacheLocator(UserWideCacheLocator):
    def __init__(self, py_func, py_file):
        super().__init__(py_func, py_file)
        # Frozen code uses relative names. App location and signing timestamps
        # must not change the cache identity when the engine inputs are unchanged.
        self._cache_path = str(cache_root() / py_func.__module__.split(".")[0])

    def get_source_stamp(self):
        return cache_root().parent.name
